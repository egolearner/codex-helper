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
        let environment = ProcessInfo.processInfo.environment
        let cli = environment["QUICK_SESSION_SMOKE_CLI"].map { URL(fileURLWithPath: $0) }
        let workspace = FileManager.default.currentDirectoryPath
        let selected = environment["QUICK_PANEL_SMOKE_DIRECTORY"] ?? workspace + "/Sources"
        defaults.set([workspace, selected], forKey: "quickDirectories")
        var submissions = [(String, String)]()
        var delivered: Result<String, Error>?
        let storage = URL(fileURLWithPath: workspace).appendingPathComponent(".build/panel-delivery/\(UUID())")
        defer { if cli != nil { try? FileManager.default.removeItem(at: storage) } }
        let queue = cli.map { executable in
            QuickSessionQueue(storage: storage, delays: []) { job, checkpoint in
                do {
                    try DesktopQuickSession.deliver(&job, executable: executable, environment: environment) { saved in
                        try checkpoint(saved)
                        if saved.desktopDelivery == .prepared, saved.lastSend == nil, let id = saved.threadID {
                            print("Prepared desktop thread \(id)")
                            fflush(stdout)
                        }
                    }
                    guard let id = job.threadID else { throw SubmissionError("Missing thread ID") }
                    DispatchQueue.main.async { delivered = .success(id) }
                } catch let pending as AwaitingDesktopPickup {
                    throw pending
                } catch {
                    DispatchQueue.main.async { delivered = .failure(error) }
                    throw error
                }
            }
        }
        queue?.restore()
        let windows = QuickSessionWindows(defaults: defaults) { directory, message in
            try queue?.enqueue(directory: directory, prompt: message)
            if cli != nil {
                print("Submitted at \(Date().timeIntervalSince1970)")
                fflush(stdout)
            }
            submissions.append((directory, message))
        }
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
            app.sendEvent(event)
            settle()
        }
        let clipboard = NSPasteboard.general
        let previous = (clipboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        var change = clipboard.changeCount
        defer {
            if clipboard.changeCount == change {
                clipboard.clearContents()
                if !previous.isEmpty { clipboard.writeObjects(previous) }
            }
        }
        func checkEditing(_ editor: NSTextView, text: String) throws {
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            key(0, "a", .command)
            guard editor.selectedRange() == NSRange(location: 0, length: text.utf16.count) else {
                throw SubmissionError("Command-A did not select the entire field")
            }
            key(8, "c", .command)
            change = clipboard.changeCount
            guard clipboard.string(forType: .string) == text, editor.string == text else {
                throw SubmissionError("Command-C did not copy the selection")
            }
            key(7, "x", .command)
            change = clipboard.changeCount
            guard editor.string.isEmpty else { throw SubmissionError("Command-X did not cut the selection") }
            key(6, "z", .command)
            guard editor.string == text else { throw SubmissionError("Command-Z did not undo the cut") }
            key(6, "Z", [.command, .shift])
            guard editor.string.isEmpty else { throw SubmissionError("Command-Shift-Z did not redo the cut") }
        }
        guard let search = panel.firstResponder as? NSTextView else { throw SubmissionError("Search is not focused") }
        try checkEditing(search, text: "Sources")
        key(125, "\u{f701}")
        key(36, "\r")
        guard let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor == false else {
            throw SubmissionError("Return did not focus the task editor")
        }
        try checkEditing(editor, text: "编辑测试\n第二行")
        key(36, "\r")
        guard panel.isVisible, submissions.isEmpty, editor.string.isEmpty else {
            throw SubmissionError("Return should leave an empty prompt open")
        }
        clipboard.clearContents()
        let firstLine = "快速会话输入验证。只回复 OK，无需使用工具。"
        clipboard.setString(firstLine, forType: .string)
        change = clipboard.changeCount
        key(9, "v", .command)
        guard editor.string == firstLine else { throw SubmissionError("Command-V did not paste in the focused editor") }
        key(36, "\r", .command)
        guard panel.isVisible, submissions.isEmpty, editor.string == firstLine + "\n" else {
            throw SubmissionError("Command-Return did not insert a newline")
        }
        editor.insertText("第二行", replacementRange: NSRange(location: NSNotFound, length: 0))
        key(36, "\r")
        guard !panel.isVisible, submissions.count == 1, submissions[0].0 == selected,
              submissions[0].1 == firstLine + "\n第二行", defaults.string(forKey: "lastQuickDirectory") == selected else {
            throw SubmissionError("Keyboard submission did not close and save the expected task")
        }
        print("Search and prompt editing shortcuts, focus, multiline paste and submission passed")
        guard let cli else { return }
        let deadline = Date(timeIntervalSinceNow: 120)
        while delivered == nil && Date() < deadline { settle() }
        guard let delivered else { throw SubmissionError("Timed out creating the thread") }
        let id = try delivered.get()
        print("Created thread \(id)")
        while Date() < deadline {
            let connection = try AppServerConnection(executable: cli, environment: environment, sharedDaemon: true)
            defer { connection.close() }
            let list = try connection.request("thread/turns/list", ["threadId": id, "itemsView": "full"])
            if let turns = list["data"] as? [[String: Any]], let turn = turns.first {
                switch turn["status"] as? String {
                case "completed":
                    let items = turn["items"] as? [[String: Any]] ?? []
                    let inputs = items.filter { $0["type"] as? String == "userMessage" }
                    let content = inputs.first?["content"] as? [[String: Any]]
                    guard turns.count == 1, inputs.count == 1, content?.first?["text"] as? String == submissions[0].1 else {
                        throw SubmissionError("Unexpected first user message")
                    }
                    print("Confirmed a completed first turn with the exact pasted message")
                    return
                case "failed": throw SubmissionError("First turn failed")
                // A different server can report an unfinished desktop-owned turn as interrupted while replaying it.
                case "interrupted" where (turn["completedAt"] as? Int) != nil:
                    throw SubmissionError("First turn was interrupted")
                default: break
                }
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        }
        throw SubmissionError("Timed out verifying the first turn")
    }
}
