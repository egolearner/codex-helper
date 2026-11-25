import Foundation

final class DesktopViewHistory {
    private struct RouteEvent {
        let date: Date
        let window: String
        let session: SessionID?
        let cloudID: UUID?
        let needsCatalogMatch: Bool
    }

    private struct LogFile {
        let url: URL
        let modified: Date
        let size: Int
    }

    private struct CachedEvents {
        let modified: Date
        let size: Int
        let events: [RouteEvent]
        let activity: [TurnEvent]
    }

    private struct TurnEvent {
        enum Kind { case host(String), progress, end }
        let date: Date
        let process: String
        let thread: UUID
        let turn: UUID?
        let kind: Kind
        var ended: Bool {
            if case .end = kind { return true }
            return false
        }
    }

    private let directory: URL
    private var cache = [URL: CachedEvents]()
    private let timestamp = ISO8601DateFormatter()
    private let dayPath = DateFormatter()

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/com.openai.codex", isDirectory: true)) {
        self.directory = directory
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        dayPath.locale = Locale(identifier: "en_US_POSIX")
        dayPath.timeZone = TimeZone(secondsFromGMT: 0)
        dayPath.dateFormat = "yyyy/MM/dd"
    }

    func latestViews(now: Date = Date(), catalog: Set<SessionID> = []) -> [SessionID: Date] {
        let files = recentFiles(now: now)
        let urls = Set(files.map(\.url))
        cache = cache.filter { urls.contains($0.key) }
        let events = files.flatMap { observations(in: $0)?.events ?? [] }.sorted { $0.date < $1.date }
        var current = [String: SessionID]()
        var latest = [SessionID: Date]()
        let cloudSessions = Dictionary(grouping: catalog.filter(\.isChatGPTHistory), by: \.id)
        for event in events {
            let session: SessionID?
            if let cloudID = event.cloudID {
                guard let candidates = cloudSessions[cloudID], candidates.count == 1 else {
                    current.removeValue(forKey: event.window)
                    continue
                }
                session = candidates.first
            } else {
                session = event.session
            }
            if event.needsCatalogMatch, let session, !catalog.contains(session) {
                continue
            }
            guard current[event.window] != session else { continue }
            current[event.window] = session
            if let session { latest[session] = event.date }
        }
        return latest
    }

    func recentExecution(since launch: Date, now: Date = Date()) -> [SessionID: Date] {
        let cutoff = max(launch, now.addingTimeInterval(-120))
        let files = recentFiles(now: now).filter { $0.modified >= launch }
        let observed: [TurnEvent] = files.flatMap { observations(in: $0)?.activity ?? [] }
        var events = observed.filter {
            guard $0.date >= launch && $0.date <= now else { return false }
            if case .host = $0.kind { return true }
            return $0.date >= cutoff
        }
        events.sort { left, right in
            if left.date == right.date { return !left.ended && right.ended }
            return left.date < right.date
        }
        var active = [UUID: TurnEvent]()
        var completed = Set<UUID>()
        var hosts = [String: [UUID: Set<String>]]()
        var resolved = [UUID: Set<String>]()
        for event in events {
            switch event.kind {
            case .host(let host):
                hosts[event.process, default: [:]][event.thread, default: []].insert(host)
            case .end:
                if let turn = event.turn { completed.insert(turn) }
                if event.turn == nil || active[event.thread]?.turn == nil || active[event.thread]?.turn == event.turn {
                    active.removeValue(forKey: event.thread)
                }
            case .progress:
                guard event.turn.map(completed.contains) != true else { continue }
                active[event.thread] = event
                resolved[event.thread] = hosts[event.process]?[event.thread] ?? []
            }
        }
        var result = [SessionID: Date]()
        for (id, event) in active {
            let candidates = resolved[id] ?? []
            guard candidates.count <= 1, candidates.first != "local" else { continue }
            result[SessionID(id: id, hostID: candidates.first)] = event.date
        }
        return result
    }

    private func recentFiles(now: Date) -> [LogFile] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let files = (0..<7).flatMap { daysAgo -> [LogFile] in
            let date = now.addingTimeInterval(-Double(daysAgo) * 86_400)
            let folder = directory.appendingPathComponent(dayPath.string(from: date), isDirectory: true)
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
            )) ?? []
            return urls.compactMap { url in
                let name = url.lastPathComponent
                guard name.hasPrefix("codex-desktop-"), name.contains("-t0-i"), url.pathExtension == "log",
                      let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                      let size = values.fileSize, size > 0, let modified = values.contentModificationDate
                else { return nil }
                return LogFile(url: url, modified: modified, size: size)
            }
        }
        return Array(files.sorted { $0.modified > $1.modified }.prefix(16))
    }

    private func observations(in file: LogFile) -> CachedEvents? {
        if let cached = cache[file.url], cached.modified == file.modified, cached.size == file.size {
            return cached
        }
        guard let handle = try? FileHandle(forReadingFrom: file.url) else { return nil }
        defer { try? handle.close() }
        let byteLimit = 8 * 1024 * 1024
        let start = max(0, file.size - byteLimit)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil,
              let data = try? handle.read(upToCount: byteLimit)
        else { return nil }

        let name = file.url.lastPathComponent
        guard let separator = name.range(of: "-t0-i") else { return nil }
        let process = String(name[..<separator.lowerBound])
        let marker = " [electron-message-handler] IAB_LIFECYCLE received browser sidebar owner sync "
        let contents = String(decoding: data, as: UTF8.self)
        let completeLines = contents.split(separator: "\n", omittingEmptySubsequences: false)
        var events = [RouteEvent]()
        var activity = [TurnEvent]()
        for line in completeLines.dropFirst(start == 0 ? 0 : 1).dropLast() {
            if let event = turnEvent(line, process: process) { activity.append(event) }
            guard let markerRange = line.range(of: marker),
                  let dateField = line[..<markerRange.lowerBound].split(separator: " ").first,
                  let date = timestamp.date(from: String(dateField))
            else { continue }
            let fields = line[markerRange.upperBound...].split(separator: " ")
            guard let route = value("ownerRoutePath", in: fields),
                  let window = value("windowId", in: fields), Int(window) != nil else { continue }

            // A temporary client ID can lag behind the route; verify the route against the catalog.
            let id: SessionID?
            var cloudID: UUID?
            var needsCatalogMatch = false
            guard let components = URLComponents(string: String(route)), components.scheme == nil,
                  components.host == nil else { continue }
            let parts = components.path.split(separator: "/")
            if (parts.count == 2 && parts[0] == "c") ||
               (parts.count == 4 && parts[0] == "g" && parts[2] == "c") {
                // Resolve cloud routes through the account-scoped desktop catalog.
                cloudID = UUID(uuidString: String(parts.last ?? ""))
                id = nil
            } else if components.path.hasPrefix("/local/"),
               let routeID = UUID(uuidString: String(components.path.dropFirst(7))) {
                guard let displayed = value("conversationId", in: fields) else { continue }
                if UUID(uuidString: String(displayed)) != routeID {
                    let prefix = "client-new-thread:"
                    guard displayed.hasPrefix(prefix),
                          UUID(uuidString: String(displayed.dropFirst(prefix.count))) != nil
                    else { continue }
                    needsCatalogMatch = true
                }
                let host = components.queryItems?.first { $0.name == "hostId" }?.value
                if host?.isEmpty == true { continue }
                id = SessionID(id: routeID, hostID: host)
            } else {
                id = nil
            }
            events.append(RouteEvent(date: date, window: "\(process):\(window)", session: id,
                                     cloudID: cloudID,
                                     needsCatalogMatch: needsCatalogMatch))
        }
        let result = CachedEvents(modified: file.modified, size: file.size, events: events, activity: activity)
        cache[file.url] = result
        return result
    }

    private func turnEvent(_ line: Substring, process: String) -> TurnEvent? {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count == 3, parts[1] == "info" else { return nil }
        let message = parts[2]
        let kind: TurnEvent.Kind
        let threadKey: String
        if message.hasPrefix("[host-app-server-manager] maybe_resume_started ") ||
            message.hasPrefix("[AppServerConnection] mcp_server_startup_status_updated ") {
            guard let host = value("hostId", in: message.split(separator: " ")), !host.isEmpty, host != "null" else { return nil }
            kind = .host(String(host))
            threadKey = "threadId"
        } else if message.hasPrefix("[host-app-server-manager] Reasoning summary item completed ") {
            kind = .progress
            threadKey = "threadId"
        } else if message.hasPrefix("[electron-message-handler] [desktop-notifications] received turn-complete ") {
            kind = .end
            threadKey = "conversationId"
        } else if message.hasPrefix("[AppServerConnection] response_routed "),
                  message.contains(" errorCode=null "), message.contains(" method=turn/") {
            if message.contains(" method=turn/start ") { kind = .progress }
            else if message.contains(" method=turn/interrupt ") { kind = .end }
            else { return nil }
            threadKey = "conversationId"
        } else { return nil }
        let fields = message.split(separator: " ")
        guard let idField = fields.last(where: { $0.hasPrefix(threadKey + "=") }),
              let thread = UUID(uuidString: String(idField.dropFirst(threadKey.count + 1))),
              let date = timestamp.date(from: String(parts[0])) else { return nil }
        let turn = fields.last(where: { $0.hasPrefix("turnId=") }).flatMap { UUID(uuidString: String($0.dropFirst(7))) }
        return TurnEvent(date: date, process: process, thread: thread, turn: turn, kind: kind)
    }

    private func value(_ name: String, in fields: [Substring]) -> Substring? {
        let key = name + "="
        return fields.first { $0.hasPrefix(key) }?.dropFirst(key.count)
    }
}
