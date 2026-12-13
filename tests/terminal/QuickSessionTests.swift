@testable import GhosttyHost
import UIKit
import XCTest

@MainActor
final class QuickSessionTests: XCTestCase {
    private let path = "/root/项目 A's $(pwd)"

    func testSaveEditAndRemoveAcrossWindows() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QuickSessionStore(defaults: defaults)
        let project = QuickSession(name: " iSH ", directory: path, command: "codex resume")
        let shell = QuickSession(name: "iSH", directory: "/tmp", command: "")
        store.replace(nil, with: project)
        store.replace(nil, with: shell)

        let other = QuickSessionStore(defaults: defaults)
        let restored = try XCTUnwrap(other.session(withIdentifier: project.identifier))
        XCTAssertEqual(restored.name, "iSH")
        XCTAssertEqual(restored.directory, path)
        XCTAssertEqual(restored.command, "codex resume")
        let edit = QuickSession(name: "iSH", directory: path, command: "codex")
        other.replace(restored, with: edit)
        XCTAssertNil(store.session(withIdentifier: project.identifier))
        store.replace(project, with: nil)
        XCTAssertEqual(store.all.map(\.command), ["codex", ""])
        store.replace(edit, with: nil)
        XCTAssertEqual(other.all.map(\.identifier), [shell.identifier])
    }

    func testEditorUsesCurrentDirectoryAndOneLine() throws {
        let editor = QuickSessionStore.shared.editor(for: nil, directory: path, title: nil)
        let fields = try XCTUnwrap(editor.textFields)
        let save = try XCTUnwrap(editor.preferredAction)
        XCTAssertEqual(fields.map(\.text), ["项目 A's $(pwd)", path, ""])
        XCTAssertTrue(save.isEnabled)
        fields[1].text = "relative"
        fields[1].sendActions(for: .editingChanged)
        XCTAssertFalse(save.isEnabled)
        fields[1].text = path
        fields[2].text = "codex\t--help"
        fields[2].sendActions(for: .editingChanged)
        XCTAssertFalse(save.isEnabled)
        fields[2].text = "codex --help"
        fields[2].sendActions(for: .editingChanged)
        XCTAssertTrue(save.isEnabled)
        XCTAssertFalse(QuickSession(name: "x", directory: path, command: "pwd\npwd").canSave)
        XCTAssertFalse(QuickSession(name: " ", directory: path, command: "").canSave)
    }

    func testWaitForStableForegroundShellAndExactGuestPath() async {
        let session = QuickSession(name: "Demo", directory: "/root/link", command: "echo '中文'; pwd")
        let resolved = path + "/é"
        // Login, home, a different UTF-8 spelling, a transient shell, a job, then the prompt.
        var paths: [String?] = [nil, "/root", path + "/e\u{301}", resolved, nil, resolved, resolved]
        let sent = expectation(description: "One command after shell startup")
        session.start(in: resolved, cancelled: { false }, shellDirectory: {
            paths.removeFirst()
        }, completion: { bytes in
            XCTAssertTrue(paths.isEmpty)
            XCTAssertEqual(bytes, Data("echo '中文'; pwd\n".utf8))
            sent.fulfill()
        })
        await fulfillment(of: [sent], timeout: 4)
    }

    func testDirectoryOnlyAndInterveningInputNeverSendReturn() async {
        let empty = QuickSession(name: "Shell", directory: path, command: "")
        empty.start(in: path, cancelled: { false }, shellDirectory: {
            XCTFail("No command to schedule")
            return nil
        }, completion: { _ in XCTFail("Unexpected input") })

        let project = QuickSession(name: "Demo", directory: path, command: "codex")
        var typed = false
        let checked = expectation(description: "Recheck input after the prompt settles")
        project.start(in: path, cancelled: {
            if typed { checked.fulfill() }
            return typed
        }, shellDirectory: {
            typed = true
            return self.path
        }, completion: { _ in XCTFail("User took over the tab") })
        await fulfillment(of: [checked], timeout: 3)
    }
}
