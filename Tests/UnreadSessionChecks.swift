import Foundation

@main struct UnreadSessionChecks {
    static func main() throws {
        let home = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/unread-checks/\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        func execute(_ file: String, _ sql: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            process.arguments = [home.appendingPathComponent(file).path, sql]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }

        let current = UUID(), previous = UUID()
        try execute("state_5.sqlite", """
            CREATE TABLE threads (id, name, title, is_pinned, updated_at_ms, updated_at, archived, attached_thread_parent_id, source);
            INSERT INTO threads VALUES ('\(current)', '', 'Current', 0, 2, 0, 0, NULL, 'cli'),
                                       ('\(previous)', '', 'Previous', 0, 1, 0, 0, NULL, 'cli');
            """)
        let key = "electron-thread-read-state-v1"
        func state(_ ids: [UUID]) throws -> String {
            let hosts = ["local:device": ids.map(\.uuidString), "remote-control:device": [previous.uuidString]]
            let data = try JSONSerialization.data(withJSONObject: ["version": 1, "unreadByIdentity": ["account": hosts]])
            return String(decoding: data, as: UTF8.self)
        }
        let store = SessionStore(home: home)
        func check(_ expected: [UUID], available: Bool = true) throws {
            let snapshot = try store.snapshot(viewedIDs: [])
            precondition(snapshot.unread.map(\.identity.id) == expected && snapshot.unreadAvailable == available,
                         "Unexpected local unread state, expected \(expected.count) entries (available: \(available))")
        }

        let legacy = try state([previous])
        try Data("{\"\(key)\":\(legacy)}".utf8).write(to: home.appendingPathComponent(".codex-global-state.json"))
        try check([previous])

        let database = ".codex-global-state.sqlite"
        try execute(database, """
            CREATE TABLE settings (scope TEXT, key TEXT, value TEXT, PRIMARY KEY (scope, key)) WITHOUT ROWID;
            INSERT INTO settings VALUES ('global', '\(key)', '\(try state([current]))'),
                                        ('other', '\(key)', '\(legacy)');
            """)
        try check([current])
        try execute(database, "UPDATE settings SET value = '\(try state([]))' WHERE scope = 'global'")
        try check([])
        try execute(database, "DELETE FROM settings WHERE scope = 'global'")
        try check([], available: false)
        print("Local unread state migration and refresh checks passed")
    }
}
