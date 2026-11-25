import CryptoKit
import Foundation

/// The local proxy carries RFC 6455 frames; a standalone server uses JSON lines.
final class ServerTransport {
    private let input: FileHandle
    private let output: FileHandle
    private let webSocket: Bool
    private var buffer = Data()
    private let limit = 64 * 1024 * 1024

    init(input: FileHandle, output: FileHandle, webSocket: Bool) {
        self.input = input
        self.output = output
        self.webSocket = webSocket
    }

    func handshake() throws {
        guard webSocket else { return }
        let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
        let headers = ["GET / HTTP/1.1", "Host: localhost", "Upgrade: websocket", "Connection: Upgrade",
                       "Sec-WebSocket-Key: \(key)", "Sec-WebSocket-Version: 13", "", ""]
        try input.write(contentsOf: Data(headers.joined(separator: "\r\n").utf8))
        let response = try read(until: Data("\r\n\r\n".utf8), maxLength: 16_384)
        let lines = String(decoding: response, as: UTF8.self).components(separatedBy: "\r\n")
        let salt = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        let expected = Data(Insecure.SHA1.hash(data: salt)).base64EncodedString()
        guard lines.first?.split(separator: " ").dropFirst().first == "101",
              lines.dropFirst().contains(where: {
                  let header = $0.split(separator: ":", maxSplits: 1)
                  return header.count == 2 && header[0].lowercased() == "sec-websocket-accept"
                      && header[1].trimmingCharacters(in: .whitespaces) == expected
              }) else { throw SubmissionError("后台服务拒绝 WebSocket 连接") }
    }

    func send(_ data: Data) throws {
        if webSocket { try frame(opcode: 1, payload: data) }
        else { try input.write(contentsOf: data + [0x0a]) }
    }

    func receive() throws -> Data {
        guard webSocket else { return try read(until: Data([0x0a]), maxLength: limit) }
        var message = Data()
        var fragmented = false
        while true {
            let header = Array(try read(count: 2))
            let final = header[0] & 0x80 != 0
            let opcode = header[0] & 0x0f
            var size = UInt64(header[1] & 0x7f)
            if size >= 126 {
                size = try read(count: size == 126 ? 2 : 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            }
            guard header[1] & 0x80 == 0, header[0] & 0x70 == 0,
                  size <= UInt64(limit - message.count),
                  opcode < 8 || (final && size <= 125) else { throw SubmissionError("后台数据帧无效") }
            let payload = try read(count: Int(size))
            switch opcode {
            case 8: throw SubmissionError("后台连接已关闭")
            case 9: try frame(opcode: 10, payload: payload)
            case 10: continue
            case 0 where fragmented, 1 where !fragmented:
                message.append(payload)
                if final { return message }
                fragmented = true
            default: throw SubmissionError("后台返回了不支持的数据帧")
            }
        }
    }

    private func frame(opcode: UInt8, payload: Data) throws {
        var bytes = Data([0x80 | opcode])
        if payload.count < 126 { bytes.append(0x80 | UInt8(payload.count)) }
        else {
            let short = payload.count <= Int(UInt16.max)
            bytes.append(short ? 0xfe : 0xff)
            let length = UInt64(payload.count).bigEndian
            bytes.append(contentsOf: withUnsafeBytes(of: length) { Array($0.suffix(short ? 2 : 8)) })
        }
        let mask = (0..<4).map { _ in UInt8.random(in: .min ... .max) }
        bytes.append(contentsOf: mask)
        bytes.append(contentsOf: payload.enumerated().map { $0.element ^ mask[$0.offset % 4] })
        try input.write(contentsOf: bytes)
    }

    private func read(until separator: Data, maxLength: Int) throws -> Data {
        while true {
            if let end = buffer.range(of: separator) {
                let data = Data(buffer[..<end.lowerBound])
                buffer.removeSubrange(..<end.upperBound)
                return data
            }
            guard buffer.count < maxLength else { throw SubmissionError("后台响应过大") }
            try fill()
        }
    }

    private func read(count: Int) throws -> Data {
        while buffer.count < count { try fill() }
        let data = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return data
    }

    private func fill() throws {
        let data = output.availableData
        guard !data.isEmpty else { throw SubmissionError("后台连接中断或超时") }
        buffer.append(data)
    }
}
