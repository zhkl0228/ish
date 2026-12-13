import GhosttyHost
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
        XCTAssertTrue(second.acceptsOutput)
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
