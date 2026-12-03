import Darwin
import Foundation
import SQLite3

struct SessionID: Hashable {
    let id: UUID
    let hostID: String?

    init(id: UUID, hostID: String? = nil) {
        self.id = id
        self.hostID = hostID == "local" ? nil : hostID
    }

    init?(storedKey: String) {
        if let id = UUID(uuidString: storedKey) {
            self.init(id: id)
        } else if let slash = storedKey.lastIndex(of: "/"), slash != storedKey.startIndex,
                  let id = UUID(uuidString: String(storedKey[storedKey.index(after: slash)...])) {
            self.init(id: id, hostID: String(storedKey[..<slash]))
        } else {
            return nil
        }
    }

    var storedKey: String {
        hostID.map { "\($0)/\(id.uuidString)" } ?? id.uuidString
    }

    var isChatGPTHistory: Bool {
        hostID?.hasPrefix("chatgpt:") == true
    }
}

struct SessionEntry: Equatable {
    let identity: SessionID
    let title: String
    let hostName: String?

    init(id: UUID, title: String) {
        self.init(identity: SessionID(id: id), title: title, hostName: nil)
    }

    init(identity: SessionID, title: String, hostName: String?) {
        self.identity = identity
        self.title = title
        self.hostName = hostName
    }

    var desktopURL: URL? {
        if identity.isChatGPTHistory {
            return nil
        }
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "threads"
        components.path = "/\(identity.id.uuidString.lowercased())"
        if let host = identity.hostID {
            components.queryItems = [URLQueryItem(name: "hostId", value: host)]
        }
        return components.url
    }
}

struct SessionSnapshot: Equatable {
    let pinned: [SessionEntry]
    let unread: [SessionEntry]
    let running: [SessionEntry]
    let viewed: [SessionEntry]
    let updated: [SessionEntry]
    let unreadAvailable: Bool
    let runningAvailable: Bool
}

struct SessionStore {
    static let recentLimit = 20

    let home: URL

    init(home: URL) { self.home = home }

    init() {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["CODEX_HOME"], path.hasPrefix("/") {
            home = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex", isDirectory: true)
        }
    }

    func snapshot(viewedIDs: [SessionID]) throws -> SessionSnapshot {
        try snapshot { _ in viewedIDs }
    }

    func snapshot(recentExecution: [SessionID: Date] = [:], resolveViews: (Set<SessionID>) -> [SessionID]) throws -> SessionSnapshot {
        let catalog = try SessionDatabase(url: home.appendingPathComponent("state_5.sqlite"))
        var local = [(entry: SessionEntry, updatedAt: Double)]()
        var pinnedIDs = [UUID]()
        try catalog.query("""
            SELECT id, coalesce(nullif(trim(name), ''), nullif(trim(title), ''), '未命名会话'),
                   is_pinned, coalesce(updated_at_ms / 1000.0, updated_at)
            FROM threads
            WHERE archived = 0 AND attached_thread_parent_id IS NULL
              AND source NOT LIKE '%subagent%'
            ORDER BY coalesce(updated_at_ms, updated_at * 1000) DESC, id
            """) { row in
            guard let id = UUID(uuidString: row.text(0)) else { return }
            local.append((SessionEntry(id: id, title: row.text(1)), row.double(3)))
            if row.integer(2) != 0 { pinnedIDs.append(id) }
        }

        let state = desktopState()
        let preferences = desktopPreferences(state)
        var seenPinned = Set<UUID>()
        let pinned = ((preferences?.pinned ?? []) + pinnedIDs).filter { seenPinned.insert($0).inserted }
        let running = try? runningIDs()
        let remote = (try? remoteEntries(state: state)) ?? []
        let entries = local + remote
        let byID = Dictionary(entries.map { ($0.entry.identity, $0.entry) }, uniquingKeysWith: { first, _ in first })
        let viewedIDs = resolveViews(Set(byID.keys))
        // Desktop execution events carry a thread ID but may omit the host.
        let identities = Dictionary(grouping: byID.keys, by: \.id)
        let remoteRunning = recentExecution.sorted { $0.value > $1.value }.compactMap { key, _ -> SessionEntry? in
            if key.hostID != nil { return key.isChatGPTHistory ? nil : byID[key] }
            guard let matches = identities[key.id], matches.count == 1, let session = matches.first,
                  session.hostID != nil, !session.isChatGPTHistory else { return nil }
            return byID[session]
        }
        let updated = entries.sorted { left, right in
            if left.updatedAt == right.updatedAt {
                return left.entry.identity.storedKey < right.entry.identity.storedKey
            }
            return left.updatedAt > right.updatedAt
        }
        return SessionSnapshot(
            pinned: pinned.compactMap { byID[SessionID(id: $0)] },
            unread: local.map(\.entry).filter { preferences?.unread?.contains($0.identity.id) == true },
            running: local.map(\.entry).filter { running?.contains($0.identity.id) == true } + remoteRunning,
            viewed: Array(viewedIDs.compactMap { byID[$0] }.prefix(Self.recentLimit)),
            updated: updated.prefix(Self.recentLimit).map(\.entry),
            unreadAvailable: preferences?.unread != nil,
            runningAvailable: running != nil || !remoteRunning.isEmpty
        )
    }

    private func desktopState() -> [String: Any] {
        let databaseURL = home.appendingPathComponent(".codex-global-state.sqlite")
        if FileManager.default.fileExists(atPath: databaseURL.path) {
            // After migration the JSON file is a stale snapshot, even when a setting is removed.
            do {
                let database = try SessionDatabase(url: databaseURL)
                var state = [String: Any]()
                try database.query("""
                    SELECT key, value FROM settings
                    WHERE scope = 'global' AND key IN (
                        'electron-thread-read-state-v1', 'pinned-thread-ids', 'codex-managed-remote-connections'
                    )
                    """) { row in
                        state[row.text(0)] = try? JSONSerialization.jsonObject(with: Data(row.text(1).utf8))
                    }
                return state
            } catch {
                return [:]
            }
        }
        let url = home.appendingPathComponent(".codex-global-state.json")
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func remoteEntries(state: [String: Any]) throws -> [(entry: SessionEntry, updatedAt: Double)] {
        let catalog = try SessionDatabase(url: home.appendingPathComponent("sqlite/codex.db"))
        let connections = state["codex-managed-remote-connections"] as? [[String: Any]] ?? []
        var names = [String: String]()
        for connection in connections {
            if let id = connection["hostId"] as? String, let name = connection["displayName"] as? String,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                names[id] = name
            }
        }
        var entries = [(SessionEntry, Double)]()
        var synchronizedChats = [(SessionEntry, Double)]()
        try catalog.query("""
            SELECT catalog.host_id, thread_id, display_title, source_updated_at, host_kind
            FROM local_thread_catalog AS catalog
            JOIN local_thread_catalog_hosts AS hosts ON hosts.host_id = catalog.host_id
            WHERE missing_candidate = 0 AND (
                (host_kind IN ('ssh', 'wsl', 'remote-control') AND source_kind IN ('cli', 'vscode'))
                OR (host_kind = 'chatgpt' AND source_kind = 'chatgpt')
            )
            """) { row in
            guard let id = UUID(uuidString: row.text(1)), !row.text(0).isEmpty, row.text(0) != "local" else { return }
            let host = row.text(0)
            let isChatGPTHistory = row.text(4) == "chatgpt"
            if isChatGPTHistory && !host.hasPrefix("chatgpt:") { return }
            let fallback = row.text(4) == "ssh" ? "SSH 主机" : "远程设备"
            let title = row.text(2).trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = SessionEntry(identity: SessionID(id: id, hostID: host),
                                     title: title.isEmpty ? "未命名会话" : title,
                                     hostName: isChatGPTHistory ? nil : names[host] ?? fallback)
            if isChatGPTHistory {
                synchronizedChats.append((entry, row.double(3)))
            } else {
                entries.append((entry, row.double(3)))
            }
        }
        // Avoid combining cached chat histories from multiple signed-in accounts.
        if Set(synchronizedChats.compactMap { $0.0.identity.hostID }).count == 1 {
            entries += synchronizedChats
        }
        return entries
    }

    private func desktopPreferences(_ state: [String: Any]) -> (pinned: [UUID], unread: Set<UUID>?)? {
        guard !state.isEmpty else { return nil }
        let pinned = (state["pinned-thread-ids"] as? [String] ?? []).compactMap(UUID.init(uuidString:))
        guard let readState = state["electron-thread-read-state-v1"] as? [String: Any],
              readState["version"] as? Int == 1,
              let identities = readState["unreadByIdentity"] as? [String: [String: [String]]]
        else { return (pinned, nil) }

        // Only use a single unambiguous identity and the local host.
        if identities.count > 1 { return (pinned, nil) }
        let local = identities.values.first?.filter { $0.key == "local" || $0.key.hasPrefix("local:") }
        if let local, local.count > 1 { return (pinned, nil) }
        let ids = local?.values.first ?? []
        return (pinned, Set(ids.compactMap(UUID.init(uuidString:))))
    }

    private func runningIDs() throws -> Set<UUID> {
        let history = try SessionDatabase(url: home.appendingPathComponent("thread_history_1.sqlite"))
        var running = Set<UUID>()
        try history.query("""
            SELECT thread_id
            FROM thread_turns AS active
            WHERE status = 'inProgress'
              AND NOT EXISTS (
                SELECT 1 FROM thread_turns AS newer
                WHERE newer.thread_id = active.thread_id
                  AND newer.rollout_ordinal > active.rollout_ordinal
              )
            """) { row in
            let id = row.text(0)
            if let uuid = UUID(uuidString: id), hasLiveWriter(id) {
                running.insert(uuid)
            }
        }
        return running
    }

    private func hasLiveWriter(_ id: String) -> Bool {
        // A saved in-progress turn can outlive the process that started it.
        let lock = home.appendingPathComponent("thread-writer-locks/\(id).lock")
        let fd = Darwin.open(lock.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return false }
        return errno == EWOULDBLOCK
    }
}

private struct SessionDatabaseError: Error {}

private final class SessionDatabase {
    struct Row {
        let statement: OpaquePointer

        func text(_ column: Int32) -> String {
            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
        }

        func integer(_ column: Int32) -> Int {
            Int(sqlite3_column_int(statement, column))
        }

        func double(_ column: Int32) -> Double {
            sqlite3_column_double(statement, column)
        }
    }

    private let db: OpaquePointer

    init(url: URL) throws {
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw SessionDatabaseError()
        }
        db = connection
        sqlite3_busy_timeout(db, 250)
    }

    deinit {
        sqlite3_close(db)
    }

    func query(_ sql: String, row: (Row) -> Void) throws {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK,
              let prepared else { throw SessionDatabaseError() }
        defer { sqlite3_finalize(prepared) }
        while true {
            switch sqlite3_step(prepared) {
            case SQLITE_ROW: row(Row(statement: prepared))
            case SQLITE_DONE: return
            default: throw SessionDatabaseError()
            }
        }
    }
}
