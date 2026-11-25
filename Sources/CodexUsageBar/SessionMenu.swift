import AppKit

final class SessionMenu: NSObject {
    private let recentPreviewLimit = 6
    private let store = SessionStore()
    private let desktopHistory = DesktopViewHistory()
    private let defaults = UserDefaults.standard
    private let viewedKey = "viewedSessionDates"
    private let legacyViewedKey = "viewedSessionIDs"
    private weak var menu: NSMenu?
    private weak var endSeparator: NSMenuItem?
    private var displayedItems: [NSMenuItem] = []
    private var lastSnapshot: SessionSnapshot?
    private var isLoading = false
    private var reloadPending = false
    private var updatedAt: Date?

    func attach(to menu: NSMenu, before separator: NSMenuItem) {
        self.menu = menu
        endSeparator = separator
        replaceItems([NSMenuItem(title: "正在读取会话…", action: nil, keyEquivalent: "")])
    }

    func refreshIfNeeded() {
        if !isLoading && (updatedAt?.timeIntervalSinceNow ?? -.infinity) < -3 { refresh() }
    }

    func refresh() {
        if isLoading {
            reloadPending = true
            return
        }
        isLoading = true
        let known = savedDates()
        let legacy = (defaults.stringArray(forKey: legacyViewedKey) ?? []).compactMap(SessionID.init(storedKey:))
        let store = self.store
        let desktopHistory = self.desktopHistory
        let desktopLaunch = NSRunningApplication.runningApplications(withBundleIdentifier: SessionOpener.desktopBundleID)
            .compactMap(\.launchDate).max()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var observed = [SessionID: Date]()
            let execution = desktopLaunch.map { desktopHistory.recentExecution(since: $0) } ?? [:]
            let snapshot = try? store.snapshot(recentExecution: execution) { catalog in
                observed = desktopHistory.latestViews(catalog: catalog)
                let ordered = Self.newestFirst(known.merging(observed, uniquingKeysWith: max))
                return ordered + legacy.filter { !ordered.contains($0) }
            }
            let desktopDates = observed
            DispatchQueue.main.async {
                guard let self else { return }
                self.saveDates(desktopDates)
                self.isLoading = false
                self.updatedAt = Date()
                self.render(snapshot)
                if self.reloadPending {
                    self.reloadPending = false
                    self.refresh()
                }
            }
        }
    }

    private func render(_ snapshot: SessionSnapshot?) {
        if let snapshot, snapshot == lastSnapshot { return }
        lastSnapshot = snapshot
        replaceItems(items(for: snapshot))
    }

    private func replaceItems(_ items: [NSMenuItem]) {
        guard let menu, let endSeparator else { return }
        for item in displayedItems { menu.removeItem(item) }
        let index = menu.index(of: endSeparator)
        for (offset, item) in items.enumerated() {
            menu.insertItem(item, at: index + offset)
        }
        displayedItems = items
    }

    func items(for snapshot: SessionSnapshot?) -> [NSMenuItem] {
        guard let snapshot else {
            return [NSMenuItem(title: "无法读取本机会话", action: nil, keyEquivalent: "")]
        }
        var items = inlineGroup("未读", entries: snapshot.unread)
        items += inlineGroup("运行中", entries: snapshot.running)
        if !items.isEmpty { items.append(.separator()) }

        let viewedPreview = snapshot.viewed.prefix(recentPreviewLimit)
        let shownViewed = Set(viewedPreview.map(\.identity))
        let updatedPreview = snapshot.updated.lazy
            .filter { !shownViewed.contains($0.identity) }
            .prefix(recentPreviewLimit)

        items.append(submenu("最近查看", entries: snapshot.viewed, emptyTitle: "暂无本机会话查看记录"))
        items += viewedPreview.map(recentPreviewItem)
        items.append(submenu("最近更新", entries: snapshot.updated))
        items += updatedPreview.map(recentPreviewItem)
        items.append(submenu("置顶", entries: snapshot.pinned))
        return items
    }

    private func recentPreviewItem(_ entry: SessionEntry) -> NSMenuItem {
        let item = sessionItem(entry)
        item.indentationLevel = 1
        return item
    }

    private func inlineGroup(_ title: String, entries: [SessionEntry]) -> [NSMenuItem] {
        guard !entries.isEmpty else { return [] }
        let heading = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        heading.isEnabled = false
        return [heading] + entries.map { entry in
            let item = sessionItem(entry)
            if title == "运行中", entry.identity.hostID != nil {
                item.toolTip = (item.toolTip ?? entry.title) + "\n桌面端在最近两分钟观察到了远程执行活动。"
            }
            return item
        }
    }

    private func submenu(
        _ title: String, entries: [SessionEntry], emptyTitle: String = "暂无会话"
    ) -> NSMenuItem {
        let item = NSMenuItem(title: "\(title)（\(entries.count)）", action: nil, keyEquivalent: "")
        let group = NSMenu(title: title)
        if entries.isEmpty {
            group.addItem(NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: ""))
        }
        entries.map(sessionItem).forEach(group.addItem)
        item.submenu = group
        return item
    }

    private func sessionItem(_ entry: SessionEntry) -> NSMenuItem {
        let normalized = entry.title.split(whereSeparator: \.isNewline).joined(separator: " ")
        let host = entry.hostName.map { " · " + $0.split(whereSeparator: \.isNewline).joined(separator: " ") } ?? ""
        let titleLimit = host.isEmpty ? 70 : 56
        let title = normalized.count > titleLimit ? String(normalized.prefix(titleLimit - 1)) + "…" : normalized
        let label = title + (host.count > 23 ? String(host.prefix(22)) + "…" : host)
        let row = NSMenuItem(title: label, action: #selector(openSession(_:)), keyEquivalent: "")
        row.target = self
        row.representedObject = entry
        row.toolTip = entry.title + host
        return row
    }

    @objc private func openSession(_ item: NSMenuItem) {
        guard let entry = item.representedObject as? SessionEntry else { return }
        SessionOpener.open(entry) { [weak self] result in
            switch result {
            case .success:
                self?.saveDates([entry.identity: Date()])
                self?.refresh()
            case .failure(let error):
                let alert = NSAlert()
                alert.messageText = "无法打开会话"
                alert.informativeText = error.localizedDescription
                if entry.identity.isChatGPTHistory {
                    alert.addButton(withTitle: "复制会话标题")
                    alert.addButton(withTitle: "关闭")
                    if alert.runModal() == .alertFirstButtonReturn {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.title, forType: .string)
                    }
                    return
                }
                alert.runModal()
            }
        }
    }

    private func savedDates() -> [SessionID: Date] {
        let values = defaults.dictionary(forKey: viewedKey) ?? [:]
        var dates = [SessionID: Date]()
        for (key, value) in values {
            if let id = SessionID(storedKey: key), let date = value as? Date { dates[id] = date }
        }
        return dates
    }

    private func saveDates(_ observed: [SessionID: Date]) {
        let saved = savedDates()
        let merged = saved.merging(observed, uniquingKeysWith: max)
        guard merged != saved else { return }
        let recent = Self.newestFirst(merged).prefix(200)
        defaults.set(Dictionary(uniqueKeysWithValues: recent.compactMap { id in
            merged[id].map { (id.storedKey, $0) }
        }), forKey: viewedKey)
    }

    private static func newestFirst(_ dates: [SessionID: Date]) -> [SessionID] {
        dates.sorted { left, right in
            if left.value == right.value { return left.key.storedKey < right.key.storedKey }
            return left.value > right.value
        }.map(\.key)
    }
}
