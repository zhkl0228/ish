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
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--gesture-test") {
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

    override func viewDidLoad() {
        super.viewDidLoad()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: FixtureController, _: UITraitCollection) in
            let prefs = controller.prefs
            controller.terminal.updateStyle(prefs.terminalStyle(for: prefs.palette))
            controller.reportAppearance()
        }
        status.text = "Starting"
        view.addSubview(status)
        view.addSubview(terminal.view)
        terminal.requestKeyboard = { [weak self] y in
            guard let self else { return }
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
        fixture.writeOutput(Data((text + "$ \u{1b}]0;Ready\u{7}").utf8))
    }
}
