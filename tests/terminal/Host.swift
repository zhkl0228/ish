import SwiftUI

public enum TestAppearance {
    public static func style(dark: Bool) -> [String: Any] {
        let prefs = UserPreferences.shared()
        let palette = dark ? prefs.theme.darkPalette : prefs.theme.lightPalette
        var style = prefs.terminalStyle(for: palette)
        style["fontSize"] = 13
        return style
    }
}

@main
struct Host: App {
    // A deterministic history in the test host's own container.
    @MainActor private static let usage: UsageMonitor = {
        let history = UsageHistory(directory: URL.cachesDirectory.appendingPathComponent("ProcessUsage"))
        let now = Date()
        do {
            try history.clear()
            for i in 0..<48 {
                let date = now.addingTimeInterval(Double(-i * 3600))
                let value = UInt64(1 + (i * 7) % 13)
                try history.record([
                    "codex": UsageAmount(cpu: value * 4_000_000, energy: value * 1_200_000_000),
                    "git": UsageAmount(cpu: 200_000, energy: 90_000_000)
                ], background: false, at: date)
                try history.record(["zsh": UsageAmount(cpu: 400_000, uncovered: 400_000),
                                    "node": UsageAmount(cpu: value * 1_000_000, energy: value * 300_000_000)],
                                   background: true, at: date)
            }
        } catch {
            fatalError("Cannot seed usage history: \(error)")
        }
        let monitor = UsageMonitor.shared
        monitor.start { _ in UsageSample(cpu: 0, energy: 0, processes: [:]) }
        return monitor
    }()

    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--usage-test") {
                UsageView(monitor: Self.usage)
            } else if ProcessInfo.processInfo.arguments.contains("--gesture-test") {
                GestureFixture()
            } else {
                Color.clear
            }
        }
    }
}

// Keep the host's keyboard callback separate from Ghostty's responder,
// just as iSH does. Let UI tests observe the native scroll and tap events.
private struct GestureFixture: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> FixtureController { FixtureController() }
    func updateUIViewController(_ controller: FixtureController, context: Context) {}
}

private final class FixtureController: UIViewController {
    private let prefs = UserPreferences.shared()
    private let fixture = TTYFixture()
    private lazy var terminal = fixture.bridge as! GhosttyBridge
    private let status = UILabel()
    private let codexScroll = ProcessInfo.processInfo.arguments.contains("--codex-scroll")
    private let mouseTest = ProcessInfo.processInfo.arguments.contains("--mouse-test")
    private let agentPrompt = ProcessInfo.processInfo.arguments.contains("--agent-prompt")
    private let input = UITextField()

    override func viewDidLoad() {
        super.viewDidLoad()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: FixtureController, _: UITraitCollection) in
            let prefs = controller.prefs
            controller.terminal.updateStyle(prefs.terminalStyle(for: prefs.palette))
            controller.reportAppearance()
        }
        status.text = "Starting"
        if mouseTest || agentPrompt { view.addSubview(input) }
        view.addSubview(status)
        view.addSubview(terminal.view)
        terminal.requestKeyboard = { [weak self] y in
            guard let self else { return }
            #if !ISH_TERMINAL_BASELINE
            if mouseTest || agentPrompt {
                let editing = input.isFirstResponder
                terminal.toggleKeyboard(for: input, softwareKeyboardVisible: true, agentPrompt: agentPrompt)
                status.text = input.isFirstResponder ? (editing ? "Keep keyboard" : "Opened") : "Closed"
                return
            }
            #endif
            status.text = y > terminal.view.bounds.midY ? "Keyboard" : "Upper tap"
        }
        terminal.scrollChanged = { [weak self] far in
            self?.status.text = far ? "History" : "Bottom"
        }
        terminal.titleChanged = { [weak self] _ in self?.reportAppearance() }
    }

    private func reportAppearance() {
        let keyboard = prefs.keyboardAppearance == .dark ? "dark" : "light"
        status.text = "Ready \(prefs.theme.name) \(prefs.palette.backgroundColor) \(keyboard)"
        status.accessibilityIdentifier = "Ready"
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        status.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 30)
        terminal.view.frame = view.bounds.inset(by: UIEdgeInsets(top: 30, left: 0, bottom: 0, right: 0))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let text = (0..<4000).map { "output \($0) 中文\r\n" }.joined()
        #if !ISH_TERMINAL_BASELINE
        if codexScroll {
            terminal.setVisible(true)
            terminal.codexForegroundGroup = { 42 }
            var notches = 0
            terminal.input = { [weak self] data in
                // Each SGR wheel report ends in M, even when reads coalesce.
                notches += data.count { $0 == 0x4d }
                self?.status.accessibilityValue = String(notches)
            }
        }
        #endif
        let mouse = mouseTest || codexScroll ? "\u{1b}[?1000h\u{1b}[?1006h" : ""
        fixture.writeOutput(Data((text + mouse + "$ \u{1b}]0;Ready\u{7}").utf8))
    }
}
