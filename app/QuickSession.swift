import UIKit

// Each edit gets a fresh identifier. A menu still open in another window
// must never run a command that changed after the menu appeared.
@MainActor
@objcMembers
public final class QuickSession: NSObject {
    public let identifier: String
    public let name: String
    public let directory: String
    public let command: String

    init(identifier: String = UUID().uuidString, name: String, directory: String, command: String) {
        self.identifier = identifier
        self.name = name.trimmingCharacters(in: .whitespaces)
        self.directory = directory
        self.command = command
    }

    // Let login finish setting up the tty and the profile change directory.
    // Check again after the prompt settles, before sending any input.
    @objc(startInDirectory:cancelled:shellDirectory:completion:)
    public func start(in resolved: String, cancelled: @escaping () -> Bool,
                      shellDirectory: @escaping () -> String?, completion: @escaping (Data?) -> Void) {
        guard !command.isEmpty else { return }
        // A cold guest boot can hold login for up to 30 seconds.
        let deadline = ContinuousClock.now + .seconds(35)
        func check(wasReady: Bool) {
            if cancelled() { return }
            guard .now < deadline else {
                completion(nil)
                return
            }
            // Swift string equality folds Unicode spellings that are distinct
            // paths in the guest filesystem.
            let ready = shellDirectory()?.utf8.elementsEqual(resolved.utf8) == true
            if ready && wasReady {
                completion(Data((command + "\n").utf8))
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ready ? 250 : 100)) {
                check(wasReady: ready)
            }
        }
        check(wasReady: false)
    }

    // The directory goes to the login profile as data. Only the command is
    // typed into the terminal, where a tab or escape would act as a key.
    var canSave: Bool {
        !name.isEmpty && directory.hasPrefix("/") &&
            directory.rangeOfCharacter(from: .newlines) == nil &&
            !directory.utf8.contains(0) &&
            command.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

@MainActor
@objcMembers
public final class QuickSessionStore: NSObject {
    public static let shared = QuickSessionStore(defaults: .standard)
    private let defaults: UserDefaults
    private let key = "Quick Sessions"

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var all: [QuickSession] {
        let entries = defaults.array(forKey: key) ?? []
        return (entries as! [[String: String]]).map {
            QuickSession(identifier: $0["id"]!, name: $0["name"]!,
                         directory: $0["directory"]!, command: $0["command"]!)
        }
    }

    public func session(withIdentifier identifier: String) -> QuickSession? {
        all.first { $0.identifier == identifier }
    }

    func replace(_ original: QuickSession?, with session: QuickSession?) {
        var entries = all
        if let original {
            guard let index = entries.firstIndex(where: { $0.identifier == original.identifier }) else { return }
            entries.remove(at: index)
            if let session { entries.insert(session, at: index) }
        } else if let session {
            entries.append(session)
        }
        defaults.set(entries.map {
            ["id": $0.identifier, "name": $0.name, "directory": $0.directory, "command": $0.command]
        }, forKey: key)
    }

    @objc(editorForSession:directory:title:)
    public func editor(for original: QuickSession?, directory: String?, title: String?) -> UIAlertController {
        let path = original?.directory ?? directory ?? "/root"
        let alert = UIAlertController(title: original == nil ? "Add Quick Session" : "Edit Quick Session",
                                      message: "Use an absolute iSH directory. The optional command runs only when you open this shortcut.",
                                      preferredStyle: .alert)
        alert.addTextField {
            $0.placeholder = "Name"
            $0.text = original?.name ?? title ?? (path as NSString).lastPathComponent
            $0.clearButtonMode = .whileEditing
        }
        for (label, value) in [("Directory", path), ("Startup command (optional)", original?.command)] {
            alert.addTextField {
                $0.placeholder = label
                $0.text = value
                $0.autocapitalizationType = .none
                $0.autocorrectionType = .no
                $0.smartDashesType = .no
                $0.smartQuotesType = .no
                $0.smartInsertDeleteType = .no
                $0.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
            }
        }

        func draft(_ fields: [UITextField]) -> QuickSession {
            QuickSession(name: fields[0].text!, directory: fields[1].text!, command: fields[2].text!)
        }
        let fields = alert.textFields!
        let save = UIAlertAction(title: "Save", style: .default) { _ in
            self.replace(original, with: draft(fields))
        }
        save.isEnabled = draft(fields).canSave
        for field in fields {
            field.addAction(UIAction { [weak alert, weak save] _ in
                guard let fields = alert?.textFields else { return }
                save?.isEnabled = draft(fields).canSave
            }, for: .editingChanged)
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let original {
            alert.addAction(UIAlertAction(title: "Delete Quick Session", style: .destructive) { _ in
                self.replace(original, with: nil)
            })
        }
        alert.addAction(save)
        alert.preferredAction = save
        return alert
    }
}
