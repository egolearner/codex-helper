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
        let events = files.flatMap(events(in:)).sorted { $0.date < $1.date }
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

    private func events(in file: LogFile) -> [RouteEvent] {
        if let cached = cache[file.url], cached.modified == file.modified, cached.size == file.size {
            return cached.events
        }
        guard let handle = try? FileHandle(forReadingFrom: file.url) else { return [] }
        defer { try? handle.close() }
        let byteLimit = 8 * 1024 * 1024
        let start = max(0, file.size - byteLimit)
        guard (try? handle.seek(toOffset: UInt64(start))) != nil,
              let data = try? handle.read(upToCount: byteLimit)
        else { return [] }

        let name = file.url.lastPathComponent
        guard let separator = name.range(of: "-t0-i") else { return [] }
        let process = name[..<separator.lowerBound]
        let marker = " [electron-message-handler] IAB_LIFECYCLE received browser sidebar owner sync "
        let contents = String(decoding: data, as: UTF8.self)
        let completeLines = contents.split(separator: "\n", omittingEmptySubsequences: false)
        var events = [RouteEvent]()
        for line in completeLines.dropFirst(start == 0 ? 0 : 1).dropLast() {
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
        cache[file.url] = CachedEvents(modified: file.modified, size: file.size, events: events)
        return events
    }

    private func value(_ name: String, in fields: [Substring]) -> Substring? {
        let key = name + "="
        return fields.first { $0.hasPrefix(key) }?.dropFirst(key.count)
    }
}
