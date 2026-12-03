import Foundation

private func testDirectory() throws -> URL {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/quick-session-tests/\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func eventually(_ predicate: () throws -> Bool) async throws {
    for _ in 0..<200 {
        if try predicate() { return }
        try await Task.sleep(nanoseconds: 25_000_000)
    }
    throw SubmissionError("Timed out waiting for queue state")
}

private func queueRestoresCheckpointAndRetriesWithoutBlockingSubmit() async throws {
    let folder = try testDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let gate = DispatchSemaphore(value: 0)
    let first = QuickSessionQueue(storage: folder, delays: [0]) { job, checkpoint in
        if job.threadID == nil {
            job.threadID = "saved-thread"
            try checkpoint(job)
            precondition(gate.wait(timeout: .now() + 5) == .success)
        } else {
            precondition(job.attempts == 1)
        }
        throw SubmissionError("offline")
    }
    first.restore()
    try first.enqueue(directory: folder.path, prompt: "多行\n任务")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    guard let file = files.first(where: { $0.pathExtension == "json" }) else { throw SubmissionError("Job was not saved") }
    func saved() throws -> QuickSubmission {
        try JSONDecoder().decode(QuickSubmission.self, from: Data(contentsOf: file))
    }
    let stored = try saved()
    precondition(stored.prompt == "多行\n任务")
    gate.signal()
    try await eventually { try saved().failure == "offline" }
    let id = try saved().id
    let restored = QuickSessionQueue(storage: folder) { job, _ in
        precondition(job.id == id && job.threadID == "saved-thread" && job.attempts == 0)
    }
    restored.restore()
    restored.retry(id)
    try await eventually { !FileManager.default.fileExists(atPath: file.path) }
}

private func pendingJobResumesAfterRelaunch() async throws {
    let folder = try testDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    var job = QuickSubmission(id: UUID(), directory: folder.path, prompt: "pending")
    job.threadID = "saved"
    job.retryAt = Date(timeIntervalSinceNow: -1)
    let file = folder.appendingPathComponent(job.id.uuidString).appendingPathExtension("json")
    try JSONEncoder().encode(job).write(to: file)
    let queue = QuickSessionQueue(storage: folder) { restored, _ in
        precondition(restored.threadID == "saved" && restored.prompt == "pending")
    }
    queue.restore()
    try await eventually { !FileManager.default.fileExists(atPath: file.path) }
}

private func resumedFirstTurnUsesProjectSettings(cli: String, desktopRunning: Bool) async throws {
    let home = try testDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let project = home.appendingPathComponent("project")
    let configFolder = project.appendingPathComponent(".codex")
    try FileManager.default.createDirectory(at: configFolder, withIntermediateDirectories: true)
    let baseConfig = """
    model = "gpt-6.2-sol"
    model_reasoning_effort = "low"
    model_provider = "offline"
    [model_providers.offline]
    name = "offline"
    base_url = "http://127.0.0.1:1/v1"
    wire_api = "responses"
    request_max_retries = 0
    stream_max_retries = 0
    [projects."\(project.path)"]
    trust_level = "trusted"
    """
    try baseConfig.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    try """
    model = "gpt-6.2-astra"
    model_reasoning_effort = "xhigh"
    """.write(to: configFolder.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    var environment = ProcessInfo.processInfo.environment
    environment["CODEX_HOME"] = home.path
    func connect() throws -> AppServerConnection {
        try AppServerConnection(executable: URL(fileURLWithPath: cli), environment: environment, sharedDaemon: false,
                                experimentalAPI: true)
    }
    var job = QuickSubmission(id: UUID(), directory: project.path, prompt: "test")
    let server = try connect()
    defer { server.close() }
    let receiver = try connect()
    defer { receiver.close() }
    if desktopRunning {
        func deliver() throws {
            try DesktopQuickSession.deliver(&job, server: server, desktopRunning: true, creator: connect,
                                           wake: { _ in true }, checkpoint: { _ in })
        }
        do {
            try deliver()
            throw SubmissionError("Desktop pickup was not requested")
        } catch is AwaitingDesktopPickup {}
        // A delayed pickup must leave the original input queued and the thread writable.
        do {
            try deliver()
            throw SubmissionError("The background service took over a delayed desktop turn")
        } catch let error as SubmissionError where error.message == "正在等待桌面端接收首条消息" {}
        guard let id = job.threadID else { throw SubmissionError("Missing queued thread ID") }
        let page = try server.request("thread/queue/list", ["threadId": id])
        guard let items = page["data"] as? [[String: Any]], items.count == 1,
              items[0]["clientUserMessageId"] as? String == job.id.uuidString.lowercased() else {
            throw SubmissionError("Expected exactly one queued user message")
        }
        _ = try receiver.request("thread/resume", ["threadId": id, "excludeTurns": true])
    } else {
        do {
            let creator = try connect()
            defer { creator.close(waitForExit: true) }
            let response = try creator.request("thread/start", ["cwd": project.path, "threadSource": "user"])
            guard let thread = response["thread"] as? [String: Any], let id = thread["id"] as? String else {
                throw SubmissionError("Missing thread ID")
            }
            _ = try creator.request("thread/name/set", ["threadId": id, "name": job.prompt])
            job.threadID = id
        }
        try receiver.submit(&job) { _ in }
    }
    guard let id = job.threadID else { throw SubmissionError("Missing thread ID") }
    let result = try receiver.request("thread/read", ["threadId": id])
    guard let thread = result["thread"] as? [String: Any], let path = thread["path"] as? String else {
        throw SubmissionError("Missing rollout path")
    }
    try await eventually {
        for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  event["type"] as? String == "turn_context", let turn = event["payload"] as? [String: Any] else { continue }
            guard turn["model"] as? String == "gpt-6.2-astra", turn["effort"] as? String == "xhigh" else {
                throw SubmissionError("The first turn lost the project model or reasoning effort")
            }
            return true
        }
        return false
    }
    print("Verified the resumed first turn used the project model and xhigh effort")
}

// Explicit opt-in: this test sends one short message to the local account.
private func realSessionSurvivesDisconnectAndReconciliation(cli: String) throws {
    let env = ProcessInfo.processInfo.environment
    let executable = URL(fileURLWithPath: cli)
    let folder = try testDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try AppServerConnection.startDaemon(executable: executable, environment: env)
    func connect() throws -> AppServerConnection {
        try AppServerConnection(executable: executable, environment: env, sharedDaemon: true)
    }
    var job = QuickSubmission(id: UUID(), directory: folder.path, prompt: "快速会话功能验证。请只回复 OK，无需使用工具。")
    let first = try connect()
    do {
        defer { first.close() }
        // Disconnect after obtaining the thread ID but before writing the first turn.
        try first.submit(&job) { _ in throw SubmissionError("simulated disconnect") }
    } catch let error as SubmissionError where error.message == "simulated disconnect" {}
    guard let id = job.threadID else { throw SubmissionError("Missing thread id") }
    Thread.sleep(forTimeInterval: 5)
    let retry = try connect()
    do {
        defer { retry.close() }
        try retry.submit(&job) { saved in precondition(saved.threadID == id) }
    }
    let next = try connect()
    defer { next.close() }
    // Reproduce recovery after acceptance without a locally recorded acknowledgement.
    for attempt in 0..<20 {
        do {
            try next.submit(&job) { _ in throw SubmissionError("Attempted a duplicate send") }
            break
        } catch let error as SubmissionError where error.message == "正在等待后台确认首条消息" && attempt < 19 {
            Thread.sleep(forTimeInterval: 0.25)
        }
    }
    let metadata = try next.request("thread/read", ["threadId": id])
    let thread = metadata["thread"] as? [String: Any]
    precondition(thread?["cwd"] as? String == folder.path)
    let history = try next.request("thread/items/list", ["threadId": id])
    guard let rows = history["data"] as? [[String: Any]] else { throw SubmissionError("Missing thread history") }
    let messages = rows.compactMap { $0["item"] as? [String: Any] }.filter { $0["type"] as? String == "userMessage" }
    precondition(messages.count == 1)
    precondition(messages.first?["clientId"] as? String == job.id.uuidString.lowercased())
    print("Verified working directory and single user message in thread \(id)")
}

@main struct QuickSessionChecks {
    static func main() async {
        do {
            try await queueRestoresCheckpointAndRetriesWithoutBlockingSubmit()
            try await pendingJobResumesAfterRelaunch()
            print("Queue and recovery checks passed")
            if let cli = ProcessInfo.processInfo.environment["QUICK_SESSION_CONFIG_TEST_CLI"] {
                try await resumedFirstTurnUsesProjectSettings(cli: cli, desktopRunning: false)
                try await resumedFirstTurnUsesProjectSettings(cli: cli, desktopRunning: true)
            }
            if let cli = ProcessInfo.processInfo.environment["QUICK_SESSION_SMOKE_CLI"] {
                try realSessionSurvivesDisconnectAndReconciliation(cli: cli)
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
