import AppKit
import Foundation

private struct RateLimitWindow {
    let usedPercent: Int
    let resetsAt: Date?
    let durationMinutes: Int?

    var remainingPercent: Int {
        max(0, min(100, 100 - usedPercent))
    }

    var compactLabel: String {
        guard let durationMinutes else { return "额度" }
        if durationMinutes == 10_080 { return "周" }
        if durationMinutes % 1_440 == 0 {
            return "\(durationMinutes / 1_440)d"
        }
        if durationMinutes % 60 == 0 {
            return "\(durationMinutes / 60)h"
        }
        return "\(durationMinutes)m"
    }
}

private struct UsageSnapshot {
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?

    var displayedWindow: RateLimitWindow? {
        let weekly = [primary, secondary].compactMap { $0 }.first { $0.durationMinutes == 10_080 }
        return weekly ?? primary ?? secondary
    }
}

private enum CodexClientError: LocalizedError {
    case executableNotFound
    case launchFailed(String)
    case timedOut
    case invalidResponse
    case server(String)

    var errorDescription: String? {
        switch self {
        case .executableNotFound:
            return "找不到 codex 可执行文件，请在菜单中手动选择"
        case .launchFailed(let message):
            return "无法启动 Codex：\(message)"
        case .timedOut:
            return "读取用量超时"
        case .invalidResponse:
            return "Codex 返回了无法识别的用量数据"
        case .server(let message):
            return "Codex 返回错误：\(message)"
        }
    }
}

private final class CodexClient {
    private let defaults = UserDefaults.standard
    private let customPathKey = "customCodexPath"

    var customExecutablePath: String? {
        defaults.string(forKey: customPathKey)
    }

    func setCustomExecutablePath(_ path: String?) {
        if let path {
            defaults.set(path, forKey: customPathKey)
        } else {
            defaults.removeObject(forKey: customPathKey)
        }
    }

    func fetch(completion: @escaping (Result<UsageSnapshot, Error>) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let result: Result<UsageSnapshot, Error>
            do {
                result = .success(try self.fetchSynchronously())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    private func fetchSynchronously() throws -> UsageSnapshot {
        guard let executableURL = locateExecutable() else {
            throw CodexClientError.executableNotFound
        }

        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()
        process.executableURL = executableURL
        process.arguments = ["app-server", "--stdio"]
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = stdin
        process.environment = processEnvironment()

        do {
            try process.run()
        } catch {
            throw CodexClientError.launchFailed(error.localizedDescription)
        }

        let timeoutWork = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + 15,
            execute: timeoutWork
        )

        defer {
            timeoutWork.cancel()
            if process.isRunning {
                process.terminate()
            }
        }

        try writeMessage(
            [
                "id": 1,
                "method": "initialize",
                "params": [
                    "clientInfo": [
                        "name": "codex-usage-bar",
                        "title": "Codex 用量",
                        "version": "1.0.0"
                    ],
                    "capabilities": [
                        "experimentalApi": false
                    ]
                ]
            ],
            to: stdin.fileHandleForWriting
        )

        _ = try readResponse(
            id: 1,
            from: stdout.fileHandleForReading,
            process: process
        )

        try writeMessage(
            ["method": "initialized"],
            to: stdin.fileHandleForWriting
        )
        try writeMessage(
            [
                "id": 2,
                "method": "account/rateLimits/read"
            ],
            to: stdin.fileHandleForWriting
        )

        let response = try readResponse(
            id: 2,
            from: stdout.fileHandleForReading,
            process: process
        )
        return try parseUsage(response)
    }

    private func writeMessage(_ object: [String: Any], to handle: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try handle.write(contentsOf: data)
    }

    private func readResponse(
        id: Int,
        from handle: FileHandle,
        process: Process
    ) throws -> [String: Any] {
        var buffer = Data()

        while process.isRunning {
            let data = handle.availableData
            if data.isEmpty {
                break
            }
            buffer.append(data)

            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<newlineIndex]
                buffer.removeSubrange(...newlineIndex)
                guard !line.isEmpty,
                      let object = try? JSONSerialization.jsonObject(with: Data(line)),
                      let dictionary = object as? [String: Any]
                else {
                    continue
                }

                if let responseID = dictionary["id"] as? NSNumber,
                   responseID.intValue == id {
                    if let error = dictionary["error"] as? [String: Any] {
                        let message = error["message"] as? String ?? "未知错误"
                        throw CodexClientError.server(message)
                    }
                    return dictionary
                }
            }
        }

        throw CodexClientError.timedOut
    }

    private func parseUsage(_ response: [String: Any]) throws -> UsageSnapshot {
        guard let result = response["result"] as? [String: Any],
              let fallbackLimits = result["rateLimits"] as? [String: Any]
        else {
            throw CodexClientError.invalidResponse
        }

        let selectedLimits: [String: Any]
        if let buckets = result["rateLimitsByLimitId"] as? [String: Any],
           let codexBucket = buckets["codex"] as? [String: Any] {
            selectedLimits = codexBucket
        } else {
            selectedLimits = fallbackLimits
        }

        return UsageSnapshot(
            primary: parseWindow(selectedLimits["primary"]),
            secondary: parseWindow(selectedLimits["secondary"])
        )
    }

    private func parseWindow(_ value: Any?) -> RateLimitWindow? {
        guard let dictionary = value as? [String: Any],
              let usedPercent = number(dictionary["usedPercent"])
        else {
            return nil
        }

        let timestamp = int64(dictionary["resetsAt"])
        return RateLimitWindow(
            usedPercent: usedPercent,
            resetsAt: timestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            durationMinutes: number(dictionary["windowDurationMins"])
        )
    }

    private func number(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    private func int64(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value
    }

    private func locateExecutable() -> URL? {
        var candidates: [String] = []
        if let customExecutablePath {
            candidates.append(customExecutablePath)
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let pathDirectories = (processEnvironment()["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        candidates.append(contentsOf: pathDirectories.map { "\($0)/codex" })
        candidates.append(contentsOf: [
            "\(home)/.asdf/shims/codex",
            "\(home)/.local/bin/codex",
            "\(home)/.volta/bin/codex",
            "\(home)/.cargo/bin/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex"
        ])

        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    private func processEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let usefulPaths = [
            "\(home)/.asdf/shims",
            "\(home)/.local/bin",
            "\(home)/.volta/bin",
            "\(home)/.cargo/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existingPath = environment["PATH"] ?? ""
        environment["PATH"] = (usefulPaths + [existingPath])
            .filter { !$0.isEmpty }
            .joined(separator: ":")
        return environment
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let client = CodexClient()
    private let sessionMenu = SessionMenu()
    private let globalHotKey = GlobalHotKey()
    private let intervalKey = "refreshIntervalSeconds"
    private let statusItem = NSStatusBar.system.statusItem(
        withLength: NSStatusItem.variableLength
    )

    private var refreshTimer: Timer?
    private var isRefreshing = false
    private var isMenuOpen = false
    private var lastSnapshot: UsageSnapshot?
    private var lastUpdatedAt: Date?

    private let timingItem = NSMenuItem(title: "重置 —  ·  刷新 —", action: nil, keyEquivalent: "")
    private let errorItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let refreshItem = NSMenuItem(title: "立即刷新", action: #selector(refreshNow), keyEquivalent: "r")
    private let intervalMenu = NSMenu(title: "刷新间隔")
    private let hotKeyItem = NSMenuItem(title: "", action: #selector(configureGlobalHotKey), keyEquivalent: "")
    private let automaticPathItem = NSMenuItem(
        title: "恢复自动查找 codex",
        action: #selector(clearCustomCodexExecutable),
        keyEquivalent: ""
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.title = "Codex …"
        statusItem.button?.toolTip = "Codex 剩余用量"
        statusItem.menu = buildMenu()
        globalHotKey.onPress = { [weak self] in
            guard let self, !self.isMenuOpen else { return }
            self.statusItem.button?.performClick(nil)
        }
        globalHotKey.restore()
        hotKeyItem.title = globalHotKey.menuTitle
        scheduleTimer()
        refreshNow()
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        [timingItem, errorItem].forEach {
            $0.isEnabled = false
            menu.addItem($0)
        }

        menu.addItem(.separator())
        let sessionEnd = NSMenuItem.separator()
        menu.addItem(sessionEnd)
        sessionMenu.attach(to: menu, before: sessionEnd)
        refreshItem.target = self
        menu.addItem(refreshItem)

        let intervalItem = NSMenuItem(title: "刷新间隔", action: nil, keyEquivalent: "")
        for (title, seconds) in [
            ("5 分钟", 300.0),
            ("15 分钟", 900.0),
            ("30 分钟", 1_800.0),
            ("1 小时", 3_600.0)
        ] {
            let item = NSMenuItem(
                title: title,
                action: #selector(changeRefreshInterval(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = seconds
            intervalMenu.addItem(item)
        }
        intervalItem.submenu = intervalMenu
        menu.addItem(intervalItem)

        hotKeyItem.target = self
        menu.addItem(hotKeyItem)

        let chooseCodexItem = NSMenuItem(
            title: "选择 codex 可执行文件…",
            action: #selector(chooseCodexExecutable),
            keyEquivalent: ""
        )
        chooseCodexItem.target = self
        menu.addItem(chooseCodexItem)

        automaticPathItem.target = self
        automaticPathItem.isHidden = client.customExecutablePath == nil
        menu.addItem(automaticPathItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: "退出 Codex 用量",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)
        updateIntervalChecks()
        updateVisibility()
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        sessionMenu.refreshIfNeeded()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    @objc private func configureGlobalHotKey() {
        globalHotKey.configure()
        hotKeyItem.title = globalHotKey.menuTitle
    }

    @objc private func refreshNow() {
        sessionMenu.refresh()
        guard !isRefreshing else { return }
        isRefreshing = true
        refreshItem.title = "正在刷新…"
        refreshItem.isEnabled = false
        errorItem.title = ""
        updateVisibility()

        client.fetch { [weak self] result in
            guard let self else { return }
            self.isRefreshing = false
            self.refreshItem.title = "立即刷新"
            self.refreshItem.isEnabled = true

            switch result {
            case .success(let snapshot):
                self.lastSnapshot = snapshot
                self.lastUpdatedAt = Date()
                self.render(snapshot)
            case .failure(let error):
                self.errorItem.title = "⚠ \(error.localizedDescription)"
                if self.lastSnapshot == nil {
                    self.statusItem.button?.title = "Codex ⚠"
                }
            }
            self.updateVisibility()
        }
    }

    private func render(_ snapshot: UsageSnapshot) {
        let window = snapshot.displayedWindow
        statusItem.button?.title = window.map { "\($0.compactLabel) \($0.remainingPercent)%" } ?? "Codex —"
        let reset = window?.resetsAt.map { dateFormatter.string(from: $0) } ?? "—"
        let refreshed = lastUpdatedAt.map { timeFormatter.string(from: $0) } ?? "—"
        timingItem.title = "重置 \(reset)  ·  刷新 \(refreshed)"
        errorItem.title = ""
    }

    private func updateVisibility() {
        errorItem.isHidden = errorItem.title.isEmpty
    }

    @objc private func changeRefreshInterval(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Double else { return }
        UserDefaults.standard.set(seconds, forKey: intervalKey)
        updateIntervalChecks()
        scheduleTimer()
    }

    private func scheduleTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(
            timeInterval: refreshInterval,
            target: self,
            selector: #selector(refreshNow),
            userInfo: nil,
            repeats: true
        )
    }

    private var refreshInterval: TimeInterval {
        let stored = UserDefaults.standard.double(forKey: intervalKey)
        return stored > 0 ? stored : 900
    }

    private func updateIntervalChecks() {
        for item in intervalMenu.items {
            guard let seconds = item.representedObject as? Double else { continue }
            item.state = seconds == refreshInterval ? .on : .off
        }
    }

    @objc private func chooseCodexExecutable() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "选择 codex 可执行文件"
        panel.prompt = "选择"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                self.errorItem.title = "⚠ 所选文件不可执行"
                self.updateVisibility()
                return
            }
            self.client.setCustomExecutablePath(url.path)
            self.automaticPathItem.isHidden = false
            self.refreshNow()
        }
    }

    @objc private func clearCustomCodexExecutable() {
        client.setCustomExecutablePath(nil)
        automaticPathItem.isHidden = true
        refreshNow()
    }

    private lazy var dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    private lazy var timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

let application = NSApplication.shared
private let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
