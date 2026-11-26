import AppKit

enum DesktopQuickSession {
    static func deliver(_ job: inout QuickSubmission, executable: URL, environment: [String: String],
                        checkpoint: (QuickSubmission) throws -> Void) throws {
        let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: SessionOpener.desktopBundleID).isEmpty
        try AppServerConnection.startDaemon(executable: executable, environment: environment)
        let server = try AppServerConnection(executable: executable, environment: environment, sharedDaemon: true)
        defer { server.close() }
        guard job.desktopDelivery != nil || (isRunning && job.threadID == nil) else {
            try server.submit(&job, checkpoint: checkpoint)
            return
        }

        if job.threadID == nil {
            // Release the writer before queueing so the desktop can run the first turn.
            let creator = try AppServerConnection(executable: executable, environment: environment, sharedDaemon: false)
            defer { creator.close() }
            let response = try creator.request("thread/start", ["cwd": job.directory, "threadSource": "user", "ephemeral": false])
            guard let thread = response["thread"] as? [String: Any], let id = thread["id"] as? String else {
                throw SubmissionError("后台未返回会话 ID")
            }
            // Naming materializes an empty thread without adding a synthetic conversation item.
            let firstLine = job.prompt.split(whereSeparator: \.isNewline)
                .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
            let title = String(firstLine.trimmingCharacters(in: .whitespaces).prefix(80))
            _ = try creator.request("thread/name/set", ["threadId": id, "name": title])
            job.threadID = id
            job.desktopDelivery = .prepared
            try checkpoint(job)
        }
        guard let id = job.threadID, UUID(uuidString: id) != nil else { throw SubmissionError("无效的会话 ID") }
        let clientID = job.id.uuidString.lowercased()
        let queued: Bool
        do {
            queued = try containsQueuedMessage(clientID, threadID: id, server: server)
        } catch let error as SubmissionError where error.rpcCode == -32601 && job.desktopDelivery == .prepared && job.lastSend == nil {
            job.desktopDelivery = nil
            try checkpoint(job)
            try server.submit(&job, checkpoint: checkpoint)
            return
        }
        if !queued {
            if let sent = job.lastSend {
                if try server.alreadyReceived(job, threadID: id) { return }
                guard job.desktopDelivery == .prepared, Date().timeIntervalSince(sent) >= 5 else {
                    throw SubmissionError("正在等待首条消息的接收记录")
                }
            }
            job.lastSend = Date()
            try checkpoint(job)
            let result = try server.request("thread/queue/add", [
                "threadId": id, "clientUserMessageId": clientID,
                "input": [["type": "text", "text": job.prompt, "text_elements": []]]
            ])
            guard let item = result["queuedSubmission"] as? [String: Any], item["clientUserMessageId"] as? String == clientID else {
                throw SubmissionError("后台未确认首条排队消息")
            }
        }
        if job.desktopDelivery == .prepared {
            job.desktopDelivery = .queued
            try checkpoint(job)
        }
        if isRunning, job.desktopDelivery == .queued, try wake(id) {
            job.desktopDelivery = .wakeRequested
            try checkpoint(job)
            throw AwaitingDesktopPickup()
        }
        // If the desktop quit or did not pick up the queue, resume the same saved input.
        _ = try server.request("thread/resume", ["threadId": id, "excludeTurns": true])
    }

    private static func containsQueuedMessage(_ clientID: String, threadID: String, server: AppServerConnection) throws -> Bool {
        var params: [String: Any] = ["threadId": threadID]
        while true {
            let page = try server.request("thread/queue/list", params)
            guard let items = page["data"] as? [[String: Any]] else { throw SubmissionError("无法核对排队消息") }
            if items.contains(where: { $0["clientUserMessageId"] as? String == clientID }) { return true }
            guard let cursor = page["nextCursor"] as? String else { return false }
            params["cursor"] = cursor
        }
    }

    private static func wake(_ threadID: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", "-b", SessionOpener.desktopBundleID, "codex://threads/wake/\(threadID)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
