import GhosttyTerminal
import IOSurface
import UIKit

// iSH owns the text input client, including its accessory bar and hardware
// shortcuts. Ghostty owns touch selection, links and pixel scrolling.
private final class GhosttyView: UITerminalView {
    var requestKeyboard: ((CGFloat) -> Void)?
    var touchDown: (() -> Void)?
    private var tapY: CGFloat = 0
    private(set) var tappedCursor = false
    private(set) var capturedTap = false
    var requestPaste: (() -> Void)?

    override func paste(_ sender: Any?) {
        if let requestPaste { requestPaste() }
        else { super.paste(sender) }
    }

    // Ghostty's stock menu calls its own clipboard binding directly.
    private func pasteMenu(_ items: [UIMenuElement]) -> [UIMenuElement] {
        guard requestPaste != nil else { return items }
        let id = UIAction.Identifier("terminal.paste")
        var menu = items
        let index = menu.firstIndex { ($0 as? UIAction)?.identifier == id }
        if index != nil || TerminalPaste.canPaste {
            let action = UIAction(title: index.map { menu[$0].title } ?? NSLocalizedString("Paste", comment: ""),
                                  image: UIImage(systemName: "doc.on.clipboard"), identifier: id) { [weak self] _ in
                self?.requestPaste?()
            }
            if let index { menu[index] = action }
            else { menu.insert(action, at: 0) }
        }
        return menu
    }

    override func touchMenuItems(for context: TerminalTouchMenuContext) -> [UIMenuElement] {
        pasteMenu(super.touchMenuItems(for: context))
    }

    override func touchSelectionMenuItems(for context: TerminalTouchSelectionMenuContext) -> [UIMenuElement] {
        pasteMenu(super.touchSelectionMenuItems(for: context))
    }

    var cursorCell: CGRect {
        // Ghostty anchors the IME at the horizontal center of its cell.
        let rect = caretRect(for: endOfDocument)
        return rect.offsetBy(dx: -rect.width / 2, dy: 0)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        touchDown?()
        if let touch = touches.first {
            let point = touch.location(in: self)
            tapY = point.y
            // Snapshot before Ghostty sends the click. The program may move
            // its cursor to this cell before the keyboard callback runs.
            capturedTap = isMouseCaptured
            tappedCursor = cursorCell.contains(point)
        }
        super.touchesBegan(touches, with: event)
    }

    override var canBecomeFirstResponder: Bool { false }

    #if !targetEnvironment(macCatalyst)
    override func toggleSoftwareKeyboard() {
        requestKeyboard?(tapY)
    }
    #endif
}

// A tty can submit data from its serial output queue without touching a
// view. The lock also serializes direct writes from UI commands with the
// stream scanner. Ghostty parses the data on its own session queue.
@objcMembers
public final class GhosttyOutput: NSObject {
    private let session: InMemoryTerminalSession
    private weak var bridge: GhosttyBridge?
    private let lock = NSLock()
    private var tracksGrid = false
    private static let limit = 256 * 1024

    fileprivate init(session: InMemoryTerminalSession, bridge: GhosttyBridge) {
        self.session = session
        self.bridge = bridge
    }

    public var acceptsOutput: Bool { session.pendingOutputByteCount < Self.limit }

    // Called outside Ghostty's lock, on whichever queue drained the backlog.
    public func onResume(_ callback: @escaping @Sendable () -> Void) {
        session.setOutputBacklogHandler(highWater: Self.limit, lowWater: Self.limit / 4) { backlogged in
            if !backlogged { callback() }
        }
    }

    fileprivate func trackGrid(_ enabled: Bool) {
        lock.withLock { tracksGrid = enabled }
    }

    public func receive(_ data: Data) {
        lock.withLock {
            data.withUnsafeBytes(observeProgramStatus)
            session.receive(data)
            if tracksGrid {
                DispatchQueue.main.async { [weak bridge] in bridge?.checkGridAfterOutput() }
            }
        }
    }

    // The embedded runtime consumes OSC 7501 without forwarding it to
    // the host. Observe just this extension, leaving the byte stream intact
    // for Ghostty. Kimi sends ST, Claude Code sends BEL. A query must be
    // answered before Ghostty replies to the DA request that follows it.
    private static let statusPrefix = Array("\u{1b}]7501;".utf8)
    private var statusFrame = [UInt8]()

    private func observeProgramStatus(_ bytes: UnsafeRawBufferPointer) {
        let prefix = Self.statusPrefix
        var i = 0
        while i < bytes.count {
            if statusFrame.isEmpty {
                guard let escape = memchr(bytes.baseAddress! + i, 0x1b, bytes.count - i) else { break }
                i = bytes.baseAddress!.distance(to: escape)
            }
            let byte = bytes[i]
            i += 1
            if statusFrame.count < prefix.count {
                if byte != prefix[statusFrame.count] {
                    statusFrame.removeAll(keepingCapacity: true)
                    if byte != 0x1b { continue }
                }
                statusFrame.append(byte)
                continue
            }
            let escaped = statusFrame.last == 0x1b
            statusFrame.append(byte)
            if escaped ? byte == 0x5c : byte == 0x07 {
                let body = statusFrame.dropFirst(prefix.count).dropLast(escaped ? 2 : 1)
                if body.elementsEqual("?".utf8) {
                    DispatchQueue.main.async { [weak bridge] in
                        bridge?.input?(Data("\u{1b}]7501;?\u{1b}\\".utf8))
                    }
                } else if let report = String(bytes: body, encoding: .utf8) {
                    let frame = Data(statusFrame)
                    DispatchQueue.main.async { [weak bridge] in
                        bridge?.programStatus?(report, frame)
                    }
                } else {
                    warnInvalidStatus("expected UTF-8")
                }
                statusFrame.removeAll(keepingCapacity: true)
            } else if escaped || statusFrame.count >= 65536 {
                warnInvalidStatus("expected BEL or ST")
                statusFrame.removeAll(keepingCapacity: true)
                if escaped {
                    statusFrame.append(0x1b)
                    i -= 1
                }
            }
        }
    }

    private func warnInvalidStatus(_ reason: String) {
        let hex = statusFrame.map { String(format: "%02x", $0) }.joined()
        NSLog("Ignoring tty OSC 7501 metadata (%@), passing output to Ghostty: %@", reason, hex)
    }
}

@MainActor
@objcMembers
public final class GhosttyBridge: NSObject, TerminalSurfaceTitleDelegate, TerminalSurfaceBellDelegate,
    TerminalSurfaceDesktopNotificationDelegate, TerminalSurfaceOpenURLDelegate,
    TerminalSurfaceSearchDelegate, TerminalSurfaceScrollbarDelegate, TerminalSurfaceLifecycleDelegate,
    TerminalSurfaceResizeDelegate {
    private let terminal = GhosttyView(frame: .zero)
    private let controller: TerminalController
    private lazy var session = InMemoryTerminalSession(
        write: { [weak self] bytes in
            DispatchQueue.main.async { [weak self] in self?.deliverInput(bytes) }
        },
        resize: { [weak self] size in
            DispatchQueue.main.async { [weak self] in self?.resized(size) }
        },
        suppressesPixelOnlyResizes: true
    )

    public var view: UIView { terminal }
    public private(set) lazy var transfers = TerminalPaste(view: terminal)
    public var requestPaste: (() -> Void)? {
        didSet { terminal.requestPaste = requestPaste }
    }
    // Terminal replies also go through input. Only explicit keyboard or
    // paste actions should cancel a pending quick session command.
    public var willSendUserInput: (() -> Void)? {
        didSet { transfers.willSendUserInput = willSendUserInput }
    }
    public var input: ((Data) -> Void)?
    public var resize: (([NSNumber]) -> Void)?
    public var programStatus: ((String, Data) -> Void)?
    public var titleChanged: ((String) -> Void)?
    public var notice: ((String) -> Void)?
    public private(set) lazy var output = GhosttyOutput(session: session, bridge: self)
    public var surfaceChanged: (() -> Void)?
    public var outputFrameRateChanged: ((Int) -> Void)?
    private var visible = false
    public var openURL: ((String) -> Void)?
    public var requestKeyboard: ((CGFloat) -> Void)? {
        didSet { terminal.requestKeyboard = requestKeyboard }
    }
    public var cursorMoved: (() -> Void)? {
        didSet { updateGridTracking() }
    }
    public var codexQuestionsChanged: ((Bool) -> Void)? {
        didSet {
            lastQuestionsCollapsed = nil
            updateGridTracking()
        }
    }
    private var lastQuestionsCollapsed: Bool?
    private var gridCheckPending = false
    public var findResults: ((Int, Int) -> Void)?
    public var scrollChanged: ((Bool) -> Void)?
    public var codexForegroundGroup: (() -> Int32)?
    private struct CodexDrag {
        let group: Int32
        let rowHeight: CGFloat
        let rowPixels: CGFloat
        var y: CGFloat
        var extra: CGFloat = 0
        var lastStep = CACurrentMediaTime()
    }
    private var codexDrag: CodexDrag?
    private var codexGlide: Task<Void, Never>?
    public private(set) var farFromBottom = false
    public var cellSize: CGSize { cursorRect.size }
    public var mouseCaptured: Bool { terminal.isMouseCaptured }
    public private(set) var columns = 0
    public private(set) var rows = 0
    private var totalRows = 0
    private var selectFirstMatch = false
    private var searchCount = 0
    private var searchIndex = -1

    public init(style: [String: Any]) {
        // The package's default theme overrides explicit palette entries.
        controller = TerminalController(theme: TerminalTheme(), terminalConfiguration: Self.configuration(style))
        super.init()
        terminal.overrideUserInterfaceStyle = Self.appearance(style)
        let center = NotificationCenter.default
        for name in [UIScene.didActivateNotification, UIScene.didEnterBackgroundNotification,
                     Notification.Name.NSProcessInfoPowerStateDidChange] {
            center.addObserver(self, selector: #selector(refreshOutputRate(_:)), name: name, object: nil)
        }
        terminal.delegate = self
        terminal.configuration = TerminalSurfaceOptions(backend: .inMemory(session), scrollBehavior: .restsAnywhere)
        terminal.controller = controller
        _ = transfers
        terminal.touchDown = { [weak self] in self?.stopCodexScroll() }
        // Observe Ghostty's direct touch pan. Its wheel, pointer and UIKit
        // history recognizers have separate input paths.
        for case let pan as UIPanGestureRecognizer in terminal.gestureRecognizers ?? []
            where pan.delegate === terminal && pan.allowedTouchTypes == [NSNumber(value: UITouch.TouchType.direct.rawValue)] {
            pan.addTarget(self, action: #selector(codexPan(_:)))
        }
        for gesture in terminal.gestureRecognizers ?? [] where gesture is UIPinchGestureRecognizer {
            gesture.isEnabled = false
        }
    }

    private func stopCodexScroll() {
        codexDrag = nil
        codexGlide?.cancel()
        codexGlide = nil
    }

    // Ghostty already sends the displacement, but waits for a whole row and
    // disables momentum when a TUI captures the mouse. Let Ghostty encode
    // each extra notch using the active mouse mode and pointer position.
    private func codexStep(_ drag: CodexDrag, direction: CGFloat) -> Bool {
        guard visible, terminal.window?.windowScene?.activationState == .foregroundActive,
              let surface = terminal.surface, surface.isMouseCaptured,
              codexForegroundGroup?() == drag.group else { return false }
        surface.sendMouseScroll(x: 0, y: Double(direction > 0 ? drag.rowPixels : -drag.rowPixels))
        return true
    }

    @objc private func codexPan(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            stopCodexScroll()
            guard pan.numberOfTouches == 1, mouseCaptured,
                  let group = codexForegroundGroup?(), group != 0 else { return }
            let velocity = pan.velocity(in: terminal)
            guard abs(velocity.y) > abs(velocity.x),
                  !terminal.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil)
            else { return }
            // The in-memory session suppresses pixel-only resize reports.
            // Sample the actual cell once per gesture.
            let height = cellSize.height
            guard height > 0 else { return }
            let point = pan.location(in: terminal)
            let drag = CodexDrag(group: group, rowHeight: height,
                                 rowPixels: (height * terminal.traitCollection.displayScale).rounded(), y: point.y)
            terminal.surface?.sendMousePos(x: Double(point.x), y: Double(point.y))
            if codexStep(drag, direction: velocity.y) { codexDrag = drag }
        case .changed:
            guard var drag = codexDrag else { return }
            guard pan.numberOfTouches == 1 else { stopCodexScroll(); return }
            // Ghostty resets translation. Accumulate the extra distance from
            // locations and send at most one extra notch every 16 ms.
            let y = pan.location(in: terminal).y
            let delta = y - drag.y
            drag.y = y
            let speed = abs(pan.velocity(in: terminal).y)
            if delta * drag.extra < 0 || speed < 300 { drag.extra = 0 }
            drag.extra += delta * min(1, max(0, (speed - 300) / 1800))
            let now = CACurrentMediaTime()
            if abs(drag.extra) >= drag.rowHeight, now - drag.lastStep >= 0.016 {
                guard codexStep(drag, direction: drag.extra) else { stopCodexScroll(); return }
                drag.extra = 0
                drag.lastStep = now
            }
            codexDrag = drag
        case .ended:
            guard let drag = codexDrag else { return }
            codexDrag = nil
            let velocity = pan.velocity(in: terminal)
            guard abs(velocity.y) > abs(velocity.x) else { return }
            let steps = min(16, Int((abs(velocity.y) - 350) / 65))
            guard steps >= 3 else { return }
            // Decelerate over at most 376 ms without queuing a burst of redraws.
            codexGlide = Task { @MainActor [weak self] in
                for i in 0..<steps {
                    do { try await Task.sleep(for: .milliseconds(16 + i)) }
                    catch { return }
                    guard !Task.isCancelled, self?.codexStep(drag, direction: velocity.y) == true else { return }
                }
            }
        default:
            stopCodexScroll()
        }
    }

    // Ghostty starts with a temporary grid. Parsing a buffered shell prompt
    // there can wrap it before the carriage return erases the line.
    private var initialGrid = (0, 0)
    private var ioViewport: InMemoryTerminalViewport?
    private var outputReady = false
    public var attachedOutput: GhosttyOutput? { outputReady && terminal.surface != nil ? output : nil }
    public var acceptsOutput: Bool { attachedOutput?.acceptsOutput == true }

    // On the phone the keyboard and safe area can already change during
    // deactivation. On iPad an inactive multiwindow scene can stay visible.
    @objc(shouldDeferLayoutForSceneState:)
    public static func shouldDeferLayout(_ state: UIScene.ActivationState) -> Bool {
        state == .background || (state == .foregroundInactive && UIDevice.current.userInterfaceIdiom == .phone)
    }

    // UIKit can lay out a background scene at several sizes for app switcher
    // snapshots. Resizing a live grid even briefly can shift rows that an
    // incremental redraw will leave untouched. Allow the first frame so a
    // new terminal can still consume output in the background.
    public func setTerminalFrame(_ frame: CGRect, sceneState: UIScene.ActivationState) {
        guard terminal.surface == nil || !Self.shouldDeferLayout(sceneState) else { return }
        terminal.frame = frame
    }

    // Ghostty suspends mailbox delivery when the view has no window.
    // A hidden, non-key window keeps titles, bells and replies flowing
    // without rendering the tab or changing its last visible dimensions.
    private var backgroundWindow: UIWindow?

    public func prepareForBackgroundOutput() {
        guard backgroundWindow == nil else { return }
        setVisible(false)
        guard let scene = terminal.window?.windowScene ??
                UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            terminal.removeFromSuperview()
            return
        }
        let host = UIWindow(windowScene: scene)
        if terminal.surface == nil { terminal.frame = host.bounds }
        backgroundWindow = host
        host.addSubview(terminal)
    }

    public func receive(_ data: Data) {
        output.receive(data)
    }

    private var tracksQuestions: Bool {
        codexQuestionsChanged != nil && visible && terminal.window?.windowScene?.activationState == .foregroundActive
    }

    private func updateGridTracking() {
        output.trackGrid(cursorMoved != nil || tracksQuestions)
        updateQuestionHint()
    }

    // Coalesce redraws while the parser catches up. Only the floating
    // letter pad needs the shorter delay to follow a moving cursor.
    fileprivate func checkGridAfterOutput() {
        guard !gridCheckPending, cursorMoved != nil || tracksQuestions else { return }
        gridCheckPending = true
        let delay = cursorMoved == nil ? 100 : 20
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self else { return }
            gridCheckPending = false
            cursorMoved?()
            updateQuestionHint()
            if session.pendingOutputByteCount > 0 { checkGridAfterOutput() }
        }
    }

    // The embedded runtime reports its conditional theme (light with no
    // theme files) even when the active iSH palette is dark. Only replace
    // the standalone response to CSI ? 996 n observed on this runtime.
    private static let lightReply = Data("\u{1b}[?997;2n".utf8)
    private func deliverInput(_ bytes: Data) {
        if bytes == Self.lightReply && terminal.overrideUserInterfaceStyle == .dark {
            input?(Data("\u{1b}[?997;1n".utf8))
        } else {
            input?(bytes)
        }
    }

    public func terminalDidAttachSurface(_ surface: TerminalSurface) {
        DispatchQueue.main.async { [weak self] in
            self?.updateOutputRate()
        }
    }

    public func terminalDidDetachSurface() {
        stopCodexScroll()
        outputReady = false
        initialGrid = (0, 0)
        frameObservers.removeAll()
        surfaceChanged?()
    }

    // Observe only while Instruments is recording a visible terminal. The
    // renderer hands IOSurfaces to Core Animation on a sublayer. Observe the
    // handoff without keeping the surface, reading pixels or adding a timer.
    private var frameObservers = [NSKeyValueObservation]()

    public func traceFrames(_ report: (() -> Void)?) {
        frameObservers.removeAll()
        guard let report else { return }
        for layer in terminal.layer.sublayers ?? [] where !(layer.delegate is UIView) {
            frameObservers.append(layer.observe(\.contents) { layer, _ in
                if layer.contents is IOSurface { report() }
            })
        }
    }

    public func setVisible(_ visible: Bool) {
        if visible { backgroundWindow = nil } else { stopCodexScroll() }
        self.visible = visible
        terminal.setSurfaceVisible(visible)
        updateOutputRate()
    }

    // Power notifications may arrive off the main thread. Keep all access
    // to the scene and screen here, away from the tty's output queue.
    @objc nonisolated private func refreshOutputRate(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.updateOutputRate() }
    }

    private func updateOutputRate() {
        updateGridTracking()
        guard visible, let scene = terminal.window?.windowScene, scene.activationState == .foregroundActive else {
            outputFrameRateChanged?(0)
            return
        }
        // Ghostty already runs its own display link at up to 120 Hz.
        let limit = ProcessInfo.processInfo.isLowPowerModeEnabled ? 60 : 120
        outputFrameRateChanged?(min(limit, scene.screen.maximumFramesPerSecond))
    }

    public func terminalDidResize(columns: Int, rows: Int) {
        guard !outputReady else { return }
        initialGrid = (columns, rows)
        // The session suppresses duplicate resizes, including across a reattach.
        publishViewport()
    }

    private func resized(_ size: InMemoryTerminalViewport) {
        ioViewport = size
        publishViewport()
    }

    private func publishViewport() {
        guard let size = ioViewport else { return }
        let grid = (Int(size.columns), Int(size.rows))
        // Wait for the I/O thread to reach the view's grid once. Subsequent
        // resizes follow the I/O thread as usual, including keyboard changes.
        guard outputReady || grid == initialGrid else { return }
        (columns, rows) = grid
        if !outputReady {
            outputReady = true
            surfaceChanged?()
        }
        resize?([NSNumber(value: size.columns), NSNumber(value: size.rows),
                 NSNumber(value: size.widthPixels), NSNumber(value: size.heightPixels)])
    }

    // iSH's built-in themes use #rgb, imported themes can use #rrggbb.
    private static func rgb(_ value: String) -> String {
        if value.count == 4 || value.count == 5 {
            return "#" + value.suffix(3).map { "\($0)\($0)" }.joined()
        }
        return "#" + value.suffix(6)
    }

    // Report the terminal background to programs using DEC mode 2031,
    // including a permanently dark theme on a light system.
    private static func appearance(_ style: [String: Any]) -> UIUserInterfaceStyle {
        let color = UInt32(rgb(style["backgroundColor"] as! String).dropFirst(), radix: 16)!
        let luminance = 0.2126 * Double(color >> 16) + 0.7152 * Double((color >> 8) & 255)
            + 0.0722 * Double(color & 255)
        return luminance < 128 ? .dark : .light
    }

    // Preserve the ANSI colors used by 1337 and the other iSH themes
    // that supply only a foreground and a background.
    private static let ansi = [
        "#2e3436", "#cc0000", "#4e9a06", "#c4a000", "#3465a4", "#75507b", "#06989a", "#d3d7cf",
        "#555753", "#ef2929", "#8ae234", "#fce94f", "#729fcf", "#ad7fa8", "#34e2e2", "#eeeeec",
    ]

    // Ghostty converts typographic points to pixels at 96 dpi. Match
    // the size in UIKit points selected in Appearance.
    private static func fontSize(_ style: [String: Any]) -> Float {
        (style["fontSize"] as! NSNumber).floatValue * 72 / 96
    }

    private static func configuration(_ style: [String: Any]) -> TerminalConfiguration {
        let family = style["fontFamily"] as! String
        let shape = style["cursorShape"] as! String
        let foreground = rgb(style["foregroundColor"] as! String)
        let background = rgb(style["backgroundColor"] as! String)
        let colors = style["colorPaletteOverrides"] as? [String] ?? ansi
        return TerminalConfiguration { config in
            config.withFontFamily(family == "ui-monospace" ? "Menlo" : family)
            config.withFontSize(fontSize(style))
            config.withWindowPaddingX(0)
            config.withWindowPaddingY(0)
            config.withCustom("window-padding-balance", "false")
            config.withForeground(foreground)
            config.withBackground(background)
            config.withCursorColor((style["cursorColor"] as? String).map(rgb) ?? foreground)
            config.withCursorText(background)
            config.withCursorStyle(["BLOCK": .block, "BEAM": .bar, "UNDERLINE": .underline][shape]!)
            config.withCursorStyleBlink(style["blinkCursor"] as! Bool)
            config.withMinimumContrast((style["minimumContrastRatio"] as! NSNumber).doubleValue)
            for (index, color) in colors.enumerated() {
                config.withPalette(index, color: rgb(color))
            }
            config.withCustom("scrollback-limit", "16777216")
            config.withCustom("copy-on-select", "false")
            config.withCustom("clipboard-read", "deny")
            config.withCustom("clipboard-write", "allow")
        }
    }

    public func updateStyle(_ style: [String: Any]) {
        terminal.overrideUserInterfaceStyle = Self.appearance(style)
        controller.setTerminalConfiguration(Self.configuration(style))
        let size = Self.fontSize(style)
        if terminal.fontSize != size {
            terminal.performBindingAction("set_font_size:\(size)")
        }
    }

    private func updateQuestionHint() {
        guard tracksQuestions, let codexQuestionsChanged else { return }
        let collapsed = codexQuestionsCollapsed
        guard collapsed != lastQuestionsCollapsed else { return }
        lastQuestionsCollapsed = collapsed
        codexQuestionsChanged(collapsed)
    }

    // Match the hint above the current composer both for the icon and at tap time.
    // A terminal title alone cannot distinguish a question from an approval.
    private var codexQuestionsCollapsed: Bool {
        guard let group = codexForegroundGroup?(), group != 0,
              let surface = terminal.surface, rows > 0, columns > 0 else { return false }
        let end = max(totalRows, rows) * columns
        let hint = "shift+← to answer"
        guard let text = surface.readCells(end - rows * columns ... end - 1, columns: columns)?.text,
              text.contains(hint) else {
            return false
        }
        // Codex 0.180.0 uses "!" for the shell composer. The hint must sit
        // directly above the composer: a slash menu can take over the keys.
        let lines = text.split(separator: "\n").reversed().lazy
            .filter { !$0.allSatisfy(\.isWhitespace) }
        var abovePrompt = lines.drop(while: {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return !line.hasPrefix("›") && line != "!" && !line.hasPrefix("! ")
        }).dropFirst().makeIterator()
        guard abovePrompt.next()?.trimmingCharacters(in: .whitespaces) == hint,
              abovePrompt.next()?.trimmingCharacters(in: .whitespaces).hasPrefix("? ") == true else {
            return false
        }

        // Each queued message starts with ↳ and may wrap onto indented lines.
        // Walk backwards so a continuation must lead back to a message.
        var continuation = false
        while let line = abovePrompt.next() {
            if line.hasPrefix("    ") {
                continuation = true
            } else if line.hasPrefix("  ↳ ") {
                continuation = false
            } else {
                return !continuation && line.trimmingCharacters(in: .whitespaces) == "• Queued follow-up inputs"
            }
        }
        return false
    }

    // Open the question without moving off its initially selected option.
    public func sendShortcutArrow(_ direction: UInt8, modifiers: UIKeyModifierFlags) {
        if modifiers.isEmpty, direction == UInt8(ascii: "A") || direction == UInt8(ascii: "B"),
           codexQuestionsCollapsed {
            sendCursorKey(UInt8(ascii: "D"), modifiers: .shift)
        } else {
            sendCursorKey(direction, modifiers: modifiers)
        }
    }

    // Ghostty encodes cursor keys in the mode the application requested.
    public func sendCursorKey(_ direction: UInt8, modifiers: UIKeyModifierFlags) {
        let key: TerminalKey
        switch direction {
        case UInt8(ascii: "A"): key = .arrowUp
        case UInt8(ascii: "B"): key = .arrowDown
        case UInt8(ascii: "C"): key = .arrowRight
        case UInt8(ascii: "D"): key = .arrowLeft
        default: preconditionFailure("Unknown cursor key \(direction)")
        }
        willSendUserInput?()
        terminal.sendKey(key, modifiers: TerminalInputModifiers(from: modifiers))
    }

    private static let specialKeys: [String: TerminalKey] = [
        UIKeyCommand.inputUpArrow: .arrowUp, UIKeyCommand.inputDownArrow: .arrowDown,
        UIKeyCommand.inputLeftArrow: .arrowLeft, UIKeyCommand.inputRightArrow: .arrowRight,
        UIKeyCommand.inputHome: .home, UIKeyCommand.inputEnd: .end,
        UIKeyCommand.inputPageUp: .pageUp, UIKeyCommand.inputPageDown: .pageDown,
        UIKeyCommand.f1: .f1, UIKeyCommand.f2: .f2, UIKeyCommand.f3: .f3,
        UIKeyCommand.f4: .f4, UIKeyCommand.f5: .f5, UIKeyCommand.f6: .f6,
        UIKeyCommand.f7: .f7, UIKeyCommand.f8: .f8, UIKeyCommand.f9: .f9,
        UIKeyCommand.f10: .f10, UIKeyCommand.f11: .f11, UIKeyCommand.f12: .f12,
    ]

    public func sendSpecialKey(_ input: String, modifiers: UIKeyModifierFlags) -> Bool {
        guard let key = Self.specialKeys[input] else { return false }
        if modifiers == .shift && !terminal.isMouseCaptured {
            switch key {
            case .pageUp: return terminal.performBindingAction("scroll_page_up")
            case .pageDown: return terminal.performBindingAction("scroll_page_down")
            case .home: return terminal.performBindingAction("scroll_to_top")
            case .end: return terminal.performBindingAction("scroll_to_bottom")
            default: break
            }
        }
        willSendUserInput?()
        return terminal.sendKey(key, modifiers: TerminalInputModifiers(from: modifiers))
    }

    public func setComposition(_ text: String) {
        if !text.isEmpty { willSendUserInput?() }
        terminal.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0))
    }

    public var cursorRect: CGRect { terminal.cursorCell }

    @objc(toggleKeyboardFor:softwareKeyboardVisible:agentPrompt:)
    public func toggleKeyboard(for responder: UIResponder, softwareKeyboardVisible: Bool, agentPrompt: Bool) {
        if !responder.isFirstResponder {
            responder.becomeFirstResponder()
        } else if softwareKeyboardVisible && (terminal.tappedCursor || (!agentPrompt && !terminal.capturedTap)) {
            responder.resignFirstResponder()
        }
    }

    public func paste(_ text: String) {
        willSendUserInput?()
        terminal.paste(text: text)
    }

    public func copySelection() {
        terminal.copy(nil)
    }

    // Move the entire logical input line to the top without sending ^L
    // to the foreground program or dropping its scrollback. Ghostty joins
    // soft wraps when reading across the boundary between two rows.
    public func clearScreen() {
        guard let surface = terminal.surface, columns > 0, rows > 0 else { return }
        let rect = cursorRect
        guard rect.height > 0, rect.width > 0 else { return }
        let y = Int((rect.minY / rect.height).rounded())
        let x = Int((rect.minX / rect.width).rounded())
        func wrapped(_ row: Int) -> Bool {
            let start = (max(totalRows - rows, 0) + row) * columns
            let text = surface.readCells(start - 1 ... start, columns: columns)?.text
            return text?.contains("\n") == false
        }
        var first = y, last = y
        while first > 0 && wrapped(first) { first -= 1 }
        while last + 1 < rows && wrapped(last + 1) { last += 1 }
        var sequence = first > 0 ? "\u{1b}[\(first)S" : ""
        if last - first + 1 < rows { sequence += "\u{1b}[\(last - first + 2);1H\u{1b}[J" }
        sequence += "\u{1b}[\(y - first + 1);\(x + 1)H"
        session.receive(sequence)
    }

    public func scrollbackText() -> String {
        let count = max(totalRows, rows) * columns
        guard count > 0 else { return "" }
        return terminal.surface?.readCells(0 ... count - 1, columns: columns)?.text ?? ""
    }

    public func performAction(_ action: String) {
        terminal.performBindingAction(action)
    }

    public func find(_ text: String, backwards: Bool, incremental: Bool) {
        if text.isEmpty {
            terminal.performBindingAction("end_search")
        } else if incremental {
            selectFirstMatch = true
            terminal.performBindingAction("search:\(text)")
        } else {
            terminal.performBindingAction(backwards ? "navigate_search:previous" : "navigate_search:next")
        }
    }

    public func terminalDidStartSearch(needle: String?) {}

    public func terminalDidEndSearch() {
        selectFirstMatch = false
        searchIndex = -1
        searchCount = 0
        findResults?(searchIndex, searchCount)
    }

    public func terminalDidUpdateSearchTotal(_ total: Int?) {
        searchCount = total ?? 0
        if selectFirstMatch && searchCount > 0 {
            selectFirstMatch = false
            terminal.performBindingAction("navigate_search:next")
        }
        findResults?(searchIndex, searchCount)
    }

    public func terminalDidUpdateSearchSelected(_ selected: Int?) {
        searchIndex = selected ?? -1
        findResults?(searchIndex, searchCount)
    }

    public func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        totalRows = Int(scrollbar.total)
        let far = scrollbar.total > scrollbar.offset + 2 * scrollbar.len
        if far != farFromBottom {
            farFromBottom = far
            scrollChanged?(far)
        }
    }

    public func terminalDidChangeTitle(_ title: String) {
        titleChanged?(title)
    }

    public func terminalDidRingBell() {
        notice?("")
    }

    public func terminalDidRequestDesktopNotification(title: String, body: String) {
        notice?(body)
    }

    public func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        openURL?(url)
    }
}
