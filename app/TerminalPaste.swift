import GhosttyTerminal
import UIKit
import UniformTypeIdentifiers

// Only this temporary directory is mounted in the guest. A provider's file
// representation can disappear as soon as its completion handler returns.
struct PasteFiles {
    static let guestDirectory = "/tmp/ish-paste"
    let root: URL
    let id = UUID().uuidString
    var directory: URL { root.appendingPathComponent(id, isDirectory: true) }

    func prune(now: Date = Date()) throws {
        let manager = FileManager.default
        let entries = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])
        for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
            let attributes = try entry.resourceValues(forKeys: [.contentModificationDateKey])
            if let date = attributes.contentModificationDate, now.timeIntervalSince(date) > 24 * 60 * 60 {
                try manager.removeItem(at: entry)
            }
        }
    }

    func remove() {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {
            // Cancelled before any provider delivered a file.
        } catch {
            NSLog("Cannot remove terminal paste %@: %@", id, error.localizedDescription)
        }
    }

    // Preserve Unicode and spaces. Neither path components nor control
    // characters supplied by a provider may reach the terminal verbatim.
    func copy(_ source: URL, name: String?, type: UTType?, index: Int) throws -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
            throw CocoaError(.fileReadUnsupportedScheme, userInfo: [NSURLErrorKey: source])
        }
        let label = name.flatMap { $0.isEmpty ? nil : $0 } ?? source.lastPathComponent
        let invalid = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/"))
        var filename = label.components(separatedBy: invalid).joined(separator: "_")
        let fileType = type ?? UTType(filenameExtension: source.pathExtension)
        let convert = fileType.map {
            $0.conforms(to: .image) && ![UTType.png, .jpeg, .gif, .webP, .svg].contains($0)
        } ?? false
        if convert {
            filename = (filename as NSString).deletingPathExtension + ".png"
        } else if let ext = fileType?.preferredFilenameExtension,
                  (filename as NSString).pathExtension.isEmpty ||
                  (fileType?.conforms(to: .image) == true && UTType(filenameExtension: (filename as NSString).pathExtension) != fileType) {
            filename += "." + ext
        }
        // A single batch may contain identically named files.
        filename = "\(index + 1)-" + filename
        let target = directory.appendingPathComponent(filename)
        if convert {
            guard let image = UIImage(contentsOfFile: source.path), let png = image.pngData() else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: source])
            }
            try png.write(to: target, options: .withoutOverwriting)
        } else {
            try FileManager.default.copyItem(at: source, to: target)
        }
        return "\(Self.guestDirectory)/\(id)/\(filename)"
    }

    // The Files clipboard supplies file URL bytes. The shelf puts back
    // NSURL objects, which UIKit delivers as binary property lists.
    static func fileURL(_ data: Data) throws -> URL {
        do {
            let url: URL?
            if data.starts(with: "bplist00".utf8) {
                url = try NSURL.object(withItemProviderData: data, typeIdentifier: UTType.fileURL.identifier) as URL
            } else {
                url = URL(dataRepresentation: data, relativeTo: nil)
            }
            guard let url, url.isFileURL else { throw CocoaError(.fileReadCorruptFile) }
            return url
        } catch {
            let hex = data.map { String(format: "%02x", $0) }.joined()
            NSLog("Cannot read public.file-url (expected file URL or archived NSURL, bytes=%@): %@", hex, error.localizedDescription)
            throw error
        }
    }

    static func quoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

@MainActor
@objcMembers
public final class TerminalPaste: NSObject, UIDropInteractionDelegate {
    public static let guestDirectory = PasteFiles.guestDirectory
    public static var mountedDirectory: URL? {
        didSet {
            if let mountedDirectory { prune(mountedDirectory) }
        }
    }

    private static func prune(_ directory: URL) {
        io.async {
            do { try PasteFiles(root: directory).prune() }
            catch { NSLog("Cannot prune terminal pastes: %@", error.localizedDescription) }
        }
    }

    var willSendUserInput: (() -> Void)?
    public var foregroundGroup: (() -> Int32)?
    public var failed: ((String) -> Void)?
    private weak var view: UITerminalView?
    private static let io = DispatchQueue(label: "app.ish.terminal.paste", qos: .userInitiated)
    private var pending: Progress?
    private var cancelButton: UIButton?

    init(view: UITerminalView) {
        self.view = view
        super.init()
        // The library's default drop delegate pastes host paths.
        for case let drop as UIDropInteraction in view.interactions where drop.delegate === view {
            view.removeInteraction(drop)
        }
        view.addInteraction(UIDropInteraction(delegate: self))
    }

    public static var canPaste: Bool {
        let board = UIPasteboard.general
        return board.hasStrings || board.hasImages || board.hasURLs ||
            board.contains(pasteboardTypes: [UTType.fileURL.identifier])
    }

    // Keep ordinary text on iSH's existing clipboard path. Checking the
    // types for menu validation must not request paste permission.
    public func pasteAttachments() -> Bool {
        let board = UIPasteboard.general
        guard board.hasImages || board.contains(pasteboardTypes: [UTType.fileURL.identifier]) ||
                (board.hasURLs && board.url?.isFileURL == true) else { return false }
        receive(board.itemProviders)
        return true
    }

    private enum Source {
        case file(UTType)
        case fileURL
        case url
        case text

        static func source(_ provider: NSItemProvider) -> Source? {
            let types = provider.registeredContentTypes
            if types.contains(.folder) { return nil }
            if let type = provider.registeredContentTypesForOpenInPlace.first(where: { !$0.conforms(to: .url) }) {
                return .file(type)
            }
            if types.contains(.fileURL) { return .fileURL }
            if let image = types.first(where: { $0.conforms(to: .image) }) { return .file(image) }
            if let type = types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .url) }),
               !type.conforms(to: .text) || provider.suggestedName?.isEmpty == false {
                return .file(type)
            }
            if provider.canLoadObject(ofClass: NSString.self) { return .text }
            if provider.canLoadObject(ofClass: NSURL.self) { return .url }
            return nil
        }
    }

    public func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        session.items.allSatisfy { Source.source($0.itemProvider) != nil }
    }

    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }

    public func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        session.progressIndicatorStyle = .none
        receive(session.items.map(\.itemProvider))
    }

    public func cancel() {
        pending?.cancel()
        finish()
    }

    private func finish() {
        pending = nil
        cancelButton?.removeFromSuperview()
        cancelButton = nil
    }

    private func offerCancellation(_ progress: Progress) {
        guard pending === progress, let view else { return }
        var config = UIButton.Configuration.filled()
        config.title = NSLocalizedString("Cancel Import", comment: "Stop a terminal paste or drop")
        config.showsActivityIndicator = true
        config.imagePadding = 8
        config.cornerStyle = .capsule
        let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in self?.cancel() })
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            button.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        ])
        cancelButton = button
    }

    @discardableResult
    func receive(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        willSendUserInput?()
        cancel()
        let sources = providers.compactMap(Source.source)
        guard sources.count == providers.count, let root = Self.mountedDirectory else {
            failed?(NSLocalizedString("Cannot import these items", comment: "Terminal paste failed"))
            return true
        }
        let files = PasteFiles(root: root)
        let group = foregroundGroup?()
        let progress = Progress(totalUnitCount: Int64(providers.count))
        pending = progress
        let io = Self.io
        progress.cancellationHandler = { io.async { files.remove() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.offerCancellation(progress)
        }

        // Start every provider during performDrop. Copy temporary URLs
        // synchronously on the provider's callback, then commit in source
        // order on the main thread only if the whole batch succeeded.
        var pieces = [String](repeating: "", count: providers.count)
        var remaining = providers.count
        Self.prune(root)
        for (index, source) in sources.enumerated() {
            let provider = providers[index]
            let name = provider.suggestedName
            let done: (Result<String, Error>) -> Void = { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.pending === progress else { return }
                    guard self.foregroundGroup?() == group, let view = self.view,
                          view.window != nil, view.surface != nil else {
                        self.cancel()
                        return
                    }
                    do {
                        pieces[index] = try result.get()
                    } catch {
                        self.cancel()
                        self.failed?(error.localizedDescription)
                        return
                    }
                    remaining -= 1
                    guard remaining == 0 else { return }
                    self.finish()
                    // Codex recognizes one image per bracketed paste. A shell
                    // receives a space between arguments and never a Return.
                    for (i, piece) in pieces.enumerated() {
                        if i != 0 { view.paste(text: " ") }
                        view.pasteWithProtection(text: piece)
                    }
                }
            }
            let copy: (URL?, UTType?, Error?) -> Void = { url, type, error in
                guard let url else {
                    done(.failure(error ?? CocoaError(.fileReadUnknown)))
                    return
                }
                if !url.isFileURL {
                    done(.success(url.absoluteString))
                    return
                }
                io.sync {
                    guard !progress.isCancelled else { return }
                    done(Result {
                        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
                        return try PasteFiles.quoted(files.copy(url, name: name, type: type, index: index))
                    })
                }
            }
            let load: Progress
            switch source {
            case .file(let type):
                load = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                    copy(url, type, error)
                }
            case .fileURL:
                // UIPasteboard can vend public.file-url as URL bytes while
                // loadObject(URL.self) asks for public.url and fails.
                load = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    guard let data else {
                        done(.failure(error ?? CocoaError(.fileReadUnknown)))
                        return
                    }
                    do { copy(try PasteFiles.fileURL(data), nil, nil) }
                    catch { done(.failure(error)) }
                }
            case .url:
                load = provider.loadObject(ofClass: URL.self) { url, error in copy(url, nil, error) }
            case .text:
                load = provider.loadObject(ofClass: NSString.self) { object, error in
                    if let text = object as? String { done(.success(text)) }
                    else { done(.failure(error ?? CocoaError(.fileReadUnknown))) }
                }
            }
            progress.addChild(load, withPendingUnitCount: 1)
        }
        return true
    }
}
