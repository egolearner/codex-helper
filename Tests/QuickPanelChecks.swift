import AppKit
import Foundation

@main struct QuickPanelChecks {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let suite = "quick-panel-check-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = FileManager.default.currentDirectoryPath
        let selected = workspace + "/Sources"
        defaults.set([workspace, selected], forKey: "quickDirectories")
        var submissions = [(String, String)]()
        let windows = QuickSessionWindows(defaults: defaults) { submissions.append(($0, $1)) }
        windows.show()
        func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }
        settle()
        guard let panel = app.windows.first(where: { $0.title == "快速新建会话" && $0.isVisible }) else {
            throw SubmissionError("Picker did not open")
        }
        func key(_ code: UInt16, _ character: String, _ modifiers: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                         timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                         characters: character, charactersIgnoringModifiers: character,
                                         isARepeat: false, keyCode: code)!
            panel.sendEvent(event)
            settle()
        }
        key(125, "\u{f701}")
        key(36, "\r")
        guard let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor == false else {
            throw SubmissionError("Return did not focus the task editor")
        }
        editor.insertText("第一行", replacementRange: NSRange(location: NSNotFound, length: 0))
        key(36, "\r")
        editor.insertText("第二行", replacementRange: NSRange(location: NSNotFound, length: 0))
        key(36, "\r", .command)
        guard !panel.isVisible, submissions.count == 1, submissions[0].0 == selected,
              submissions[0].1 == "第一行\n第二行", defaults.string(forKey: "lastQuickDirectory") == selected else {
            throw SubmissionError("Keyboard submission did not close and save the expected task")
        }
        print("Directory selection, editor focus, multiline input and immediate dismissal passed")
    }
}
