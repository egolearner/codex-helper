import Darwin
import Foundation

struct SubmissionError: LocalizedError {
    let message: String
    let rpcCode: Int?
    init(_ message: String, rpcCode: Int? = nil) {
        self.message = message
        self.rpcCode = rpcCode
    }
    var errorDescription: String? { message }
}

/// A single synchronous JSON-RPC connection, used only from a background queue.
final class AppServerConnection {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let transport: ServerTransport
    private var nextID = 0
    private let timeout: DispatchWorkItem

    init(executable: URL, environment: [String: String], sharedDaemon: Bool, experimentalAPI: Bool = false) throws {
        process.executableURL = executable
        process.environment = environment
        process.arguments = ["app-server", sharedDaemon ? "proxy" : "--stdio"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        transport = ServerTransport(input: input.fileHandleForWriting, output: output.fileHandleForReading,
                                    webSocket: sharedDaemon)
        timeout = Self.deadline(for: process, seconds: sharedDaemon ? 45 : 15)
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        do {
            try transport.handshake()
            _ = try request("initialize", [
                "clientInfo": ["name": "codex-usage-bar", "title": "Codex 用量", "version": "1.0.0"],
                "capabilities": ["experimentalApi": sharedDaemon || experimentalAPI]
            ])
            try write(["method": "initialized"])
        } catch {
            close()
            throw error
        }
    }

    static func startDaemon(executable: URL, environment: [String: String]) throws {
        let daemon = Process()
        daemon.executableURL = executable
        daemon.environment = environment
        daemon.arguments = ["app-server", "daemon", "start"]
        daemon.standardInput = FileHandle.nullDevice
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        let timeout = deadline(for: daemon, seconds: 30)
        defer { timeout.cancel() }
        daemon.waitUntilExit()
        guard daemon.terminationStatus == 0 else {
            throw SubmissionError("后台服务启动失败，请检查所选 CLI 是否支持 app-server daemon start。")
        }
    }

    private static func deadline(for process: Process, seconds: Double) -> DispatchWorkItem {
        let item = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }

    func close(waitForExit: Bool = false) {
        timeout.cancel()
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        if waitForExit { process.waitUntilExit() }
    }

    private func write(_ message: [String: Any]) throws {
        try transport.send(JSONSerialization.data(withJSONObject: message))
    }

    func request(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        nextID += 1
        try write(["id": nextID, "method": method, "params": params])
        while true {
            let data = try transport.receive()
            if data.isEmpty { continue }
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard object?["method"] == nil, object?["id"] as? Int == nextID else { continue }
            if let error = object?["error"] as? [String: Any] {
                throw SubmissionError(error["message"] as? String ?? "后台请求失败（\(method)）", rpcCode: error["code"] as? Int)
            }
            guard let result = object?["result"] as? [String: Any] else {
                throw SubmissionError("后台响应缺少结果（\(method)）")
            }
            return result
        }
    }
}
