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
            if let cli = ProcessInfo.processInfo.environment["QUICK_SESSION_SMOKE_CLI"] {
                try realSessionSurvivesDisconnectAndReconciliation(cli: cli)
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
