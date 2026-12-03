import Foundation

struct QuickSubmission: Codable {
    enum DesktopDelivery: String, Codable { case prepared, queued, wakeRequested }
    let id: UUID
    let directory: String
    let prompt: String
    var threadID: String?
    var lastSend: Date?
    var desktopDelivery: DesktopDelivery?
    var attempts = 0
    var retryAt: Date?
    var failure: String?
}

struct AwaitingDesktopPickup: Error {}

extension AppServerConnection {
    func quickModelSettings(in directory: String) throws -> [String: Any] {
        let result = try request("config/read", ["cwd": directory])
        guard let config = result["config"] as? [String: Any] else {
            throw SubmissionError("无法读取工作目录的有效配置")
        }
        var settings: [String: Any] = [:]
        if let model = config["model"] as? String { settings["model"] = model }
        if let effort = config["model_reasoning_effort"] as? String { settings["effort"] = effort }
        return settings
    }

    func submit(_ job: inout QuickSubmission, checkpoint: (QuickSubmission) throws -> Void) throws {
        let threadID: String
        if let existing = job.threadID {
            threadID = existing
            let metadata = try request("thread/read", ["threadId": existing])
            let thread = metadata["thread"] as? [String: Any]
            let status = thread?["status"] as? [String: Any]
            let state = status?["type"] as? String
            if try alreadyReceived(job, threadID: existing) { return }
            // History can lag behind acceptance. Never steer an active turn on retry.
            guard Date().timeIntervalSince(job.lastSend ?? .distantPast) >= 5,
                  state == "idle" || state == "notLoaded" else {
                throw SubmissionError("正在等待后台确认首条消息")
            }
            if state == "notLoaded" {
                _ = try request("thread/resume", ["threadId": existing, "excludeTurns": true])
            }
        } else {
            let result = try request("thread/start", ["cwd": job.directory, "ephemeral": false])
            guard let thread = result["thread"] as? [String: Any], let id = thread["id"] as? String else {
                throw SubmissionError("后台未返回会话 ID")
            }
            threadID = id
            job.threadID = id
        }
        job.lastSend = Date()
        try checkpoint(job)
        // A resumed empty thread can lose the settings resolved at creation.
        var params = try quickModelSettings(in: job.directory)
        params["threadId"] = threadID
        params["clientUserMessageId"] = job.id.uuidString.lowercased()
        params["input"] = [["type": "text", "text": job.prompt, "text_elements": []]]
        let result = try request("turn/start", params)
        guard let turn = result["turn"] as? [String: Any], turn["id"] is String else {
            throw SubmissionError("后台未确认首条消息")
        }
    }

    func alreadyReceived(_ job: QuickSubmission, threadID: String) throws -> Bool {
        var params: [String: Any] = ["threadId": threadID, "sortDirection": "asc", "itemsView": "full", "limit": 4]
        var hasTurns = false
        repeat {
            let page: [String: Any]
            do { page = try request("thread/turns/list", params) }
            catch let error as SubmissionError where error.message.contains("unavailable before first user message") {
                return false
            }
            guard let turns = page["data"] as? [[String: Any]] else { throw SubmissionError("无法核对会话记录") }
            hasTurns = hasTurns || !turns.isEmpty
            for turn in turns {
                for item in turn["items"] as? [[String: Any]] ?? [] where item["type"] as? String == "userMessage" {
                    if let clientID = item["clientId"] as? String {
                        if UUID(uuidString: clientID) == job.id { return true }
                    } else if let content = item["content"] as? [[String: Any]],
                              content.count == 1, content[0]["text"] as? String == job.prompt {
                        return true
                    }
                }
            }
            guard let cursor = page["nextCursor"] as? String else { break }
            params["cursor"] = cursor
        } while true
        if hasTurns { throw SubmissionError("正在等待后台确认首条消息") }
        return false
    }
}

final class QuickSessionQueue {
    typealias Deliver = (inout QuickSubmission, (QuickSubmission) throws -> Void) throws -> Void
    private let storage: URL
    private let deliver: Deliver
    private let worker = DispatchQueue(label: "quick-session-delivery", qos: .utility)
    private let delays: [TimeInterval]
    private var failed = [UUID: QuickSubmission]()
    var onFailures: (([QuickSubmission]) -> Void)?
    var onStorageError: ((String) -> Void)?

    init(storage: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexUsageBar/QuickSessions"),
         delays: [TimeInterval] = [2, 10, 30], deliver: @escaping Deliver) {
        self.storage = storage
        self.delays = delays
        self.deliver = deliver
    }

    // Restore before accepting new work so a newly saved job is scheduled only once.
    func restore() {
        do {
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            for file in try FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)
                where file.pathExtension == "json" {
                do {
                    let job = try JSONDecoder().decode(QuickSubmission.self, from: Data(contentsOf: file))
                    worker.async {
                        if job.failure == nil { self.schedule(job) } else { self.reportFailure(job) }
                    }
                } catch { reportStorageError(error) }
            }
        } catch { reportStorageError(error) }
    }

    func enqueue(directory: String, prompt: String) throws {
        let job = QuickSubmission(id: UUID(), directory: directory, prompt: prompt)
        try save(job)
        worker.async { self.schedule(job) }
    }

    func retry(_ id: UUID) {
        worker.async {
            guard var job = self.failed[id] else { return }
            job.attempts = 0
            job.failure = nil
            job.retryAt = nil
            do {
                try self.save(job)
                self.failed.removeValue(forKey: id)
                self.publishFailures()
                self.schedule(job)
            } catch { self.reportStorageError(error) }
        }
    }

    private func url(_ job: QuickSubmission) -> URL {
        storage.appendingPathComponent(job.id.uuidString).appendingPathExtension("json")
    }

    private func save(_ job: QuickSubmission) throws {
        try JSONEncoder().encode(job).write(to: url(job), options: .atomic)
    }

    private func schedule(_ job: QuickSubmission) {
        worker.asyncAfter(deadline: .now() + max(0, job.retryAt?.timeIntervalSinceNow ?? 0)) {
            self.attempt(job)
        }
    }

    private func attempt(_ saved: QuickSubmission) {
        var job = saved
        do {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: job.directory, isDirectory: &directory), directory.boolValue else {
                throw SubmissionError("工作目录不存在：\(job.directory)")
            }
            try deliver(&job, save)
            try FileManager.default.removeItem(at: url(job))
        } catch is AwaitingDesktopPickup {
            job.retryAt = Date().addingTimeInterval(5)
            do { try save(job) } catch { reportStorageError(error) }
            schedule(job)
        } catch {
            job.attempts += 1
            if job.attempts <= delays.count {
                job.retryAt = Date().addingTimeInterval(delays[job.attempts - 1])
            } else {
                job.failure = error.localizedDescription
            }
            do { try save(job) } catch { reportStorageError(error) }
            if job.failure != nil { reportFailure(job) } else { schedule(job) }
        }
    }

    private func reportFailure(_ job: QuickSubmission) {
        failed[job.id] = job
        publishFailures()
    }

    private func publishFailures() {
        let snapshot = failed.values.sorted { $0.id.uuidString < $1.id.uuidString }
        DispatchQueue.main.async { self.onFailures?(snapshot) }
    }

    private func reportStorageError(_ error: Error) {
        DispatchQueue.main.async { self.onStorageError?("任务队列读写失败：\(error.localizedDescription)") }
    }
}
