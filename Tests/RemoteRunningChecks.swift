import Foundation

@main struct RemoteRunningChecks {
    static func main() throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/remote-running-checks/\(UUID())")
        let logs = home.appendingPathComponent("logs/2026/01/01")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        try fm.createDirectory(at: home.appendingPathComponent("sqlite"), withIntermediateDirectories: true)
        let id = UUID(), turn = UUID()
        func database(_ path: String, _ sql: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            process.arguments = [home.appendingPathComponent(path).path, sql]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }
        try database("state_5.sqlite", """
        CREATE TABLE threads (id, name, title, is_pinned, updated_at_ms, updated_at, archived, attached_thread_parent_id, source);
        """)
        try database("sqlite/codex.db", """
        CREATE TABLE local_thread_catalog_hosts (host_id, host_kind);
        CREATE TABLE local_thread_catalog (host_id, thread_id, display_title, source_updated_at, source_kind, missing_candidate);
        INSERT INTO local_thread_catalog_hosts VALUES ('device','remote-control'),('ssh-host','ssh');
        INSERT INTO local_thread_catalog SELECT host_id,'\(id)','Test',1,'vscode',0 FROM local_thread_catalog_hosts;
        """)
        let fixture = """
        2026-01-01T01:00:01.000Z info [AppServerConnection] response_routed conversationId=\(id) errorCode=null method=turn/start requestId=1
        2026-01-01T01:00:02.000Z info [host-app-server-manager] maybe_resume_started hostId=device threadId=\(id)
        2026-01-01T01:00:03.000Z info [AppServerConnection] response_routed conversationId=\(id) errorCode=1 method=turn/start requestId=2
        2026-01-01T01:00:04.000Z info [host-app-server-manager] Reasoning summary item completed threadId=\(id) turnId=\(turn)
        2026-01-01T01:00:05.000Z info [electron-message-handler] [desktop-notifications] received turn-complete conversationId=\(id) turnId=\(turn)
        2026-01-01T01:00:06.000Z info [host-app-server-manager] Reasoning summary item completed threadId=\(id) turnId=\(turn)
        2026-01-01T01:00:07.000Z info [AppServerConnection] response_routed conversationId=\(id) errorCode=null method=turn/start requestId=3
        2026-01-01T01:00:08.000Z info [AppServerConnection] response_routed conversationId=\(id) errorCode=null method=turn/interrupt requestId=4
        2026-01-01T01:00:09.000Z info [AppServerConnection] response_routed conversationId=\(id) errorCode=null method=turn/start requestId=5

        """
        try Data(fixture.utf8).write(to: logs.appendingPathComponent("codex-desktop-test-t0-i1.log"))
        let history = DesktopViewHistory(directory: home.appendingPathComponent("logs"))
        let store = SessionStore(home: home)
        let start = ISO8601DateFormatter().date(from: "2026-01-01T01:00:00Z")!
        func listed(_ seconds: Double, launch: Double = 0) throws -> [SessionID] {
            let activity = history.recentExecution(since: start.addingTimeInterval(launch), now: start.addingTimeInterval(seconds))
            return try store.snapshot(recentExecution: activity) { _ in [] }.running.map(\.identity)
        }
        let device = SessionID(id: id, hostID: "device")
        for (seconds, expected) in [(1, false), (3, false), (4, true), (5, false), (6, false),
                                    (7, true), (8, false), (9, true), (130, false)] {
            let result = try listed(Double(seconds))
            precondition(result == (expected ? [device] : []), "Unexpected running list at \(seconds)s")
        }
        let relaunched = try listed(11, launch: 10)
        precondition(relaunched.isEmpty)
        print("Remote host matching, execution, completion, interruption, expiry and relaunch checks passed")
    }
}
