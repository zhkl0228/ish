@testable import GhosttyHost
import UniformTypeIdentifiers
import UIKit
import XCTest

@MainActor
final class GhosttyTests: XCTestCase {
    private let style = TestAppearance.style(dark: true)
    private let esc = "\u{1b}"
    private let bell = "\u{7}"

    private func host() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        return window
    }

    private func waitFor(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                         until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !ready() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func attach(_ bridge: GhosttyBridge, to window: UIWindow) async throws {
        let host = try XCTUnwrap(window.rootViewController?.view)
        bridge.view.frame = host.bounds.insetBy(dx: 10, dy: 90)
        bridge.updateStyle(style)
        host.addSubview(bridge.view)
        bridge.setVisible(true)
        try await waitFor("a usable grid") {
            bridge.acceptsOutput && bridge.rows > 15 && bridge.columns > 20 && bridge.cellSize.width > 0
        }
    }

    func test1337AndLiveThemeChange() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let bridge = GhosttyBridge(style: style)
        var replies = [String]()
        bridge.input = { replies.append(String(decoding: $0, as: UTF8.self)) }
        try await attach(bridge, to: window)
        let colors = ["00ff00", "000000", "00ff00",
                      "2e3436", "cc0000", "4e9a06", "c4a000", "3465a4", "75507b", "06989a", "d3d7cf",
                      "555753", "ef2929", "8ae234", "fce94f", "729fcf", "ad7fa8", "34e2e2", "eeeeec"]
        let codes = ["10", "11", "12"] + (0..<16).map { "4;\($0)" }
        for code in codes {
            bridge.receive(Data("\(esc)]\(code);?\(bell)".utf8))
        }
        bridge.receive(Data("\(esc)[?996n".utf8))
        try await waitFor("1337 palette replies") { replies.count >= 20 }
        for (code, color) in zip(codes, colors) {
            var rgb = [String]()
            var remaining = color[...]
            while !remaining.isEmpty {
                rgb.append(String(repeating: String(remaining.prefix(2)), count: 2))
                remaining = remaining.dropFirst(2)
            }
            let reply = "\(esc)]\(code);rgb:\(rgb.joined(separator: "/"))\(bell)"
            XCTAssertTrue(replies.contains(reply), "Missing \(reply.debugDescription)")
        }
        XCTAssertTrue(replies.contains("\(esc)[?997;1n"))
        let light = TestAppearance.style(dark: false)
        XCTAssertEqual(light["foregroundColor"] as? String, "#060")
        XCTAssertEqual((light["colorPaletteOverrides"] as? [String])?.count, 16)
        bridge.updateStyle(light)
        bridge.receive(Data("\(esc)]11;?\(bell)\(esc)]12;?\(bell)\(esc)[?996n".utf8))
        try await waitFor("new background, cursor and scheme") {
            replies.contains("\(self.esc)]11;rgb:ffff/ffff/ffff\(self.bell)") &&
            replies.contains("\(self.esc)]12;rgb:0000/6666/0000\(self.bell)") &&
            replies.contains("\(self.esc)[?997;2n")
        }
    }

    private func pasteRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        TerminalPaste.mountedDirectory = root
        addTeardownBlock {
            await MainActor.run { TerminalPaste.mountedDirectory = nil }
            try FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func transfers(_ bridge: GhosttyBridge) throws -> TerminalPaste {
        let drops = bridge.view.interactions.compactMap { $0 as? UIDropInteraction }
        XCTAssertEqual(drops.count, 1)
        return try XCTUnwrap(drops.first?.delegate as? TerminalPaste)
    }

    private func provider(_ data: Data, type: UTType, name: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) { complete in
            complete(data, nil)
            return nil
        }
        return provider
    }

    func testPasteClipboardImageAndText() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let root = try pasteRoot()
        let bridge = GhosttyBridge(style: style)
        try await attach(bridge, to: window)
        let paste = try transfers(bridge)
        var input = ""
        bridge.input = { input += String(decoding: $0, as: UTF8.self) }
        paste.failed = { XCTFail($0) }
        let clipboard = UIPasteboard.general
        clipboard.string = "中文\nline two"
        XCTAssertTrue(TerminalPaste.canPaste)
        XCTAssertFalse(paste.pasteAttachments())
        XCTAssertEqual(clipboard.string, "中文\nline two")
        XCTAssertTrue(input.isEmpty)
        clipboard.image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 3)).image {
            $0.fill(CGRect(x: 0, y: 0, width: 2, height: 3))
        }
        XCTAssertTrue(TerminalPaste.canPaste)
        XCTAssertTrue(paste.pasteAttachments())
        try await waitFor("image path") { !input.isEmpty }
        XCTAssertTrue(input.hasPrefix("'/tmp/ish-paste/"), input)
        XCTAssertFalse(input.contains("\n"))
        let path = input.dropFirst().dropLast().dropFirst("/tmp/ish-paste/".count)
        let saved = root.appendingPathComponent(String(path))
        XCTAssertTrue(["png", "jpg", "jpeg"].contains(saved.pathExtension.lowercased()), saved.lastPathComponent)
        XCTAssertNotNil(UIImage(contentsOfFile: saved.path))
    }

    func testPasteFilesAsSeparateArguments() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let root = try pasteRoot()
        let bridge = GhosttyBridge(style: style)
        try await attach(bridge, to: window)
        let paste = try transfers(bridge)
        paste.failed = { XCTFail($0) }
        var input = ""
        var title = ""
        bridge.input = { input += String(decoding: $0, as: UTF8.self) }
        bridge.titleChanged = { title = $0 }
        bridge.receive(Data("\(esc)[?2004h\(esc)]0;ready\(bell)".utf8))
        try await waitFor("bracketed paste") { title == "ready" }
        let name = "单 引'号$;文件.txt"
        let first = provider(Data("first".utf8), type: .plainText, name: name)
        let second = provider(Data("second".utf8), type: .plainText, name: name)
        XCTAssertTrue(paste.receive([first, second]))
        try await waitFor("two paths") { input.contains("2-单") }
        let batches = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(batches.count, 1)
        let batch = try XCTUnwrap(batches.first)
        let prefix = "/tmp/ish-paste/\(batch)"
        let expected = ["'\(prefix)/1-单 引'\\''号$;文件.txt'", " ", "'\(prefix)/2-单 引'\\''号$;文件.txt'"]
        XCTAssertEqual(input, expected.map { "\(esc)[200~\($0)\(esc)[201~" }.joined())
        for (i, contents) in ["first", "second"].enumerated() {
            let url = root.appendingPathComponent("\(batch)/\(i+1)-\(name)")
            XCTAssertEqual(try Data(contentsOf: url), Data(contents.utf8))
        }
    }

    func testCancelChangedJobAndFailedBatch() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let root = try pasteRoot()
        let bridge = GhosttyBridge(style: style)
        try await attach(bridge, to: window)
        let paste = try transfers(bridge)
        bridge.input = { XCTFail("Unexpected paste: \($0)") }
        var group: Int32 = 7
        paste.foregroundGroup = { group }
        let good = provider(Data([1]), type: .pdf, name: "test.pdf")
        let failed = NSItemProvider()
        failed.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { complete in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                complete(nil, CocoaError(.fileReadCorruptFile))
            }
            return nil
        }
        var errors = [String]()
        paste.failed = { errors.append($0) }
        paste.receive([good, failed])
        try await waitFor("partial batch") { (try? FileManager.default.contentsOfDirectory(atPath: root.path).count) == 1 }
        paste.cancel()
        try await waitFor("cancel cleanup") { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) == [] }
        paste.receive([good])
        group += 1
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        paste.receive([good, failed])
        try await waitFor("provider failure") { errors.count == 1 }
        try await waitFor("failure cleanup") { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) == [] }
    }

    func testFileURLAndPlainTextDrop() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let root = try pasteRoot()
        let bridge = GhosttyBridge(style: style)
        try await attach(bridge, to: window)
        let paste = try transfers(bridge)
        paste.failed = { XCTFail($0) }
        var input = ""
        bridge.input = { input += String(decoding: $0, as: UTF8.self) }
        paste.receive([NSItemProvider(object: "普通 text" as NSString)])
        try await waitFor("plain dropped text") { input == "普通 text" }
        input = ""
        let original = root.appendingPathComponent("文件 1.txt")
        let bytes = Data("hello".utf8)
        try bytes.write(to: original)
        var copies = [URL]()
        // Files can put URL bytes on the pasteboard. The shelf restores
        // saved file URLs as NSURL objects.
        for value: Any in [original.dataRepresentation, original as NSURL] {
            input = ""
            UIPasteboard.general.items = [[UTType.fileURL.identifier: value]]
            XCTAssertTrue(TerminalPaste.canPaste)
            XCTAssertTrue(paste.pasteAttachments())
            try await waitFor("file URL") { !input.isEmpty }
            XCTAssertTrue(input.hasPrefix("'/tmp/ish-paste/"), input)
            XCTAssertTrue(input.hasSuffix("文件 1.txt'"), input)
            let relative = String(input.dropFirst().dropLast().dropFirst("/tmp/ish-paste/".count))
            copies.append(root.appendingPathComponent(relative))
        }
        try FileManager.default.removeItem(at: original)
        XCTAssertNotEqual(copies[0], copies[1])
        for url in copies { XCTAssertEqual(try Data(contentsOf: url), bytes) }
    }

    func testPasteNameAndImageConversion() throws {
        let root = try pasteRoot()
        let files = PasteFiles(root: root)
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("image")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image {
            $0.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        try XCTUnwrap(image.jpegData(compressionQuality: 0.9)).write(to: source)
        let path = try files.copy(source, name: "../test\n\(esc) 中文", type: .image, index: 0)
        XCTAssertEqual(path, "/tmp/ish-paste/\(files.id)/1-.._test__ 中文.png")
        let png = try Data(contentsOf: files.directory.appendingPathComponent("1-.._test__ 中文.png"))
        XCTAssertEqual(Array(png.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
    }

    func testRemoveOnlyExpiredPasteBatches() throws {
        let root = try pasteRoot()
        let files = PasteFiles(root: root)
        let old = PasteFiles(root: root)
        let other = root.appendingPathComponent("other")
        let manager = FileManager.default
        for url in [files.directory, old.directory, other] {
            try manager.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let yesterday = Date(timeIntervalSinceNow: -90_000)
        for url in [old.directory, other] {
            try manager.setAttributes([.modificationDate: yesterday], ofItemAtPath: url.path)
        }
        try files.prune()
        XCTAssertFalse(manager.fileExists(atPath: old.directory.path))
        XCTAssertTrue(manager.fileExists(atPath: files.directory.path))
        XCTAssertTrue(manager.fileExists(atPath: other.path))
    }

    func testSessionAndKeyboard() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let bridge = GhosttyBridge(style: style)
        var input = Data()
        var title = ""
        var statuses = [String]()
        var notices = [String]()
        bridge.input = { input.append($0) }
        bridge.titleChanged = { title = $0 }
        bridge.programStatus = { report, _ in statuses.append(report) }
        bridge.notice = { notices.append($0) }
        try await attach(bridge, to: window)
        let query = "\(esc)]7501;?\(esc)\\"
        // The status reply must precede DA. A later query is a separate
        // exchange, so don't race its reply against the asynchronous parser.
        for byte in "\(query)\(esc)[c".utf8 { bridge.receive(Data([byte])) }
        try await waitFor("DA") { input.last == 99 }
        XCTAssertEqual(input, Data("\(query)\(esc)[?62;22;52c".utf8))
        input.removeAll()
        let messages = "\(esc)]7501;state=working:app=codex\(esc)\\\(esc)]7501;?\(bell)"
        for byte in messages.utf8 { bridge.receive(Data([byte])) }
        bridge.receive(Data("\(esc)]0;my title\(bell)\(esc)[?2004h\(esc)]52;c;Y29waWVkIOKckw==\(bell)".utf8))
        bridge.receive(Data("\(bell)\(esc)]9;Claude Code: Claude is waiting for your input\(bell)".utf8))
        try await waitFor("title, status and notifications") { title == "my title" && !input.isEmpty && notices.count == 2 }
        XCTAssertEqual(statuses, ["state=working:app=codex"])
        XCTAssertEqual(input, Data(query.utf8))
        XCTAssertEqual(UIPasteboard.general.string, "copied ✓")
        XCTAssertEqual(notices, ["", "Claude Code: Claude is waiting for your input"])
        input.removeAll()
        bridge.setComposition("中文")
        bridge.setComposition("")
        bridge.paste("foo")
        bridge.sendCursorKey(65, modifiers: [])
        try await waitFor("bracketed paste and normal arrow") {
            input == Data("\(self.esc)[200~foo\(self.esc)[201~\(self.esc)[A".utf8)
        }
        bridge.receive(Data("\(esc)[?1h\(esc)]0;application\(bell)".utf8))
        try await waitFor("application cursor mode") { title == "application" }
        bridge.sendCursorKey(65, modifiers: [])
        try await waitFor("application arrow") { input.suffix(3) == Data("\(self.esc)OA".utf8) }
    }

    #if !ISH_TERMINAL_BASELINE
    func testCodexQuestionArrows() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let bridge = GhosttyBridge(style: style)
        var input = Data()
        bridge.input = { input.append($0) }
        try await attach(bridge, to: window)
        let up = UInt8(ascii: "A"), down = UInt8(ascii: "B")
        let queue = "• Queued follow-up inputs\r\n  ? 2 questions\r\n    shift+← to answer  \r\n   \r\n› Ask Codex"
        bridge.receive(Data("\(esc)[?1049h\(queue)".utf8))
        try await waitFor("collapsed questions") { bridge.scrollbackText().contains("› Ask Codex") }
        bridge.codexForegroundGroup = { 0 }
        bridge.sendShortcutArrow(up, modifiers: [])
        bridge.codexForegroundGroup = { 42 }
        bridge.sendShortcutArrow(down, modifiers: .control)
        bridge.sendCursorKey(down, modifiers: [])
        bridge.sendShortcutArrow(up, modifiers: [])
        bridge.sendShortcutArrow(down, modifiers: [])
        try await waitFor("shortcut arrows and unmodified cursor movement") {
            input == Data("\(self.esc)[A\(self.esc)[1;5B\(self.esc)[B\(self.esc)[1;2D\(self.esc)[1;2D".utf8)
        }
        input.removeAll()
        bridge.receive(Data("\r\nSome output\r\n› New prompt".utf8))
        try await waitFor("later prompt") { bridge.scrollbackText().contains("New prompt") }
        bridge.sendShortcutArrow(up, modifiers: [])
        try await waitFor("ordinary history navigation") { input == Data("\(self.esc)[A".utf8) }
        input.removeAll()
        bridge.receive(Data("\(esc)[H\(esc)[2J› First choice\r\n  Second choice".utf8))
        try await waitFor("expanded choices") { bridge.scrollbackText().contains("Second choice") }
        bridge.sendShortcutArrow(down, modifiers: [])
        bridge.sendShortcutArrow(up, modifiers: [])
        try await waitFor("choice navigation") { input == Data("\(self.esc)[B\(self.esc)[A".utf8) }
    }

    func testCodexQuestionsDuringConversation() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let bridge = GhosttyBridge(style: style)
        try await attach(bridge, to: window)
        bridge.codexForegroundGroup = { 42 }
        var outlined = false
        var input = Data()
        bridge.codexQuestionsChanged = { outlined = $0 }
        bridge.input = { input.append($0) }
        let header = "• Queued follow-up inputs\r\n"
        let messages = "  ↳ queued text\r\n  ↳ second message\r\n    message second message\r\n"
        let question = "  ? 1 question\r\n    shift+← to answer\r\n"
        let prompt = "› Ask Codex"
        let clear = "\(esc)[H\(esc)[2J"
        let down = UInt8(ascii: "B")
        bridge.receive(Data((clear + header + messages + question + prompt).utf8))
        try await waitFor("question following queued messages") { outlined }
        bridge.sendShortcutArrow(down, modifiers: [])
        try await waitFor("open the pending question") { input == Data("\(self.esc)[1;2D".utf8) }

        // Submitting a normal message dismisses the question. Shift+Left now edits the queue.
        input.removeAll()
        let edit = "    shift+← edit last queued message\r\n"
        bridge.receive(Data((clear + header + messages + edit + prompt).utf8))
        try await waitFor("restore arrows after submission") { !outlined }
        bridge.sendShortcutArrow(down, modifiers: [])
        try await waitFor("leave the queue alone") { input == Data("\(self.esc)[B".utf8) }

        input.removeAll()
        bridge.receive(Data((clear + header + question + "! echo ok").utf8))
        try await waitFor("question in shell mode") { outlined }
        bridge.sendShortcutArrow(down, modifiers: [])
        try await waitFor("open from shell mode") { input == Data("\(self.esc)[1;2D".utf8) }

        // The slash command menu takes the arrow keys even while the hint remains visible.
        bridge.receive(Data((clear + header + question + "› /model\r\n  /fast\r\n› /").utf8))
        try await waitFor("leave slash command navigation intact") { !outlined }
        bridge.receive(Data((clear + header + question + "!").utf8))
        try await waitFor("empty shell composer") { outlined }
        bridge.receive(Data((clear + header + question + "› ordinary reply").utf8))
        try await waitFor("draft reply") { bridge.scrollbackText().contains("› ordinary reply") }
        XCTAssertTrue(outlined)
        bridge.receive(Data((clear + "  ↳ ordinary reply\r\n" + prompt).utf8))
        try await waitFor("dismissed question") { !outlined }
    }

    func testCodexQuestionHintFollowsRedraws() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let bridge = GhosttyBridge(style: style)
        try await attach(bridge, to: window)
        bridge.codexForegroundGroup = { 42 }
        var hints = [Bool]()
        bridge.codexQuestionsChanged = { hints.append($0) }
        XCTAssertEqual(hints, [false])

        let queue = "• Queued follow-up inputs\r\n  ? 2 questions\r\n    shift+← to answer\r\n\r\n› Ask Codex"
        bridge.receive(Data(queue.utf8))
        try await waitFor("Shift on collapsed questions") { hints == [false, true] }
        bridge.receive(Data("\(esc)[H\(esc)[2J› First choice\r\n  Second choice".utf8))
        try await waitFor("plain arrows on expansion") { hints == [false, true, false] }

        bridge.setVisible(false)
        bridge.receive(Data("\(esc)[H\(esc)[2J\(queue)".utf8))
        try await waitFor("question in a hidden tab") { bridge.scrollbackText().contains("› Ask Codex") }
        XCTAssertEqual(hints, [false, true, false])
        bridge.setVisible(true)
        XCTAssertEqual(hints, [false, true, false, true])
        bridge.codexQuestionsChanged = nil
        bridge.receive(Data("\(esc)[H\(esc)[2J› New prompt".utf8))
        try await waitFor("ordinary prompt") { bridge.scrollbackText().contains("New prompt") }
        XCTAssertEqual(hints, [false, true, false, true])
        bridge.codexQuestionsChanged = { hints.append($0) }
        XCTAssertEqual(hints.last, false)
    }
    #endif

    func testLongOutputAndTabSwitch() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let first = GhosttyBridge(style: style)
        var selected = -1
        var matches = 0
        first.findResults = { selected = $0; matches = $1 }
        try await attach(first, to: window)
        let lines = (0..<4000).map { "output \($0) 中文\r\n" }.joined()
        let data = Data(lines.utf8)
        // Split both UTF-8 code points and lines across tty writes.
        for i in stride(from: 0, to: data.count, by: 511) {
            first.receive(data.subdata(in: i..<min(i + 511, data.count)))
        }
        try await waitFor("end of the transcript") { first.scrollbackText().contains("output 3999 中文") }
        first.performAction("scroll_to_top")
        try await waitFor("scroll indicator") { first.farFromBottom }
        first.prepareForBackgroundOutput()
        first.receive(Data("hidden-output\r\n".utf8))

        let second = GhosttyBridge(style: style)
        second.prepareForBackgroundOutput()
        try await waitFor("background grid") { second.acceptsOutput }
        second.receive(Data("other-tab".utf8))
        try await attach(second, to: window)
        try await waitFor("second tab") { second.scrollbackText().contains("other-tab") }
        second.prepareForBackgroundOutput()
        try await attach(first, to: window)
        let previousRows = first.rows
        var larger = style
        larger["fontSize"] = 16
        first.updateStyle(larger)
        first.view.frame.size.height -= 60
        try await waitFor("smaller grid") { first.rows < previousRows }
        first.performAction("scroll_to_bottom")
        try await waitFor("bottom of first tab") { !first.farFromBottom && first.scrollbackText().contains("hidden-output") }
        first.find("output 3501", backwards: false, incremental: true)
        try await waitFor("selected match") { matches == 1 && selected == 0 }
        first.performAction("end_search")
        XCTAssertEqual(first.scrollbackText().split(separator: "\n"), (lines + "hidden-output\r\n").split(separator: "\r\n"))
    }

    func testClearPreservesWrappedPrompt() async throws {
        let window = try host()
        defer { window.isHidden = true }
        let bridge = GhosttyBridge(style: style)
        try await attach(bridge, to: window)
        let line = String(repeating: "x", count: bridge.columns + 7)
        bridge.receive(Data("history\r\n\(line)\(esc)[1B\rdiscard\(esc)[1A".utf8))
        try await waitFor("screen contents") { bridge.scrollbackText().contains("discard") }
        bridge.clearScreen()
        try await waitFor("cleared screen") { bridge.scrollbackText() == "history\n\(line)" }
        XCTAssertEqual(bridge.cursorRect.minY, bridge.cellSize.height, accuracy: 0.5)
        bridge.receive(Data("\(esc)[3J".utf8))
        try await waitFor("cleared scrollback") { bridge.scrollbackText() == line }
    }
}
