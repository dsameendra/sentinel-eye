// An open WebSocket (RFC 6455 framing) on a verified loopback transport, shared by the live client (`MSEClient`)
// and the playback socket (`PlaybackSocket`). It reads only when `receive()` is called, so a consumer that stops
// calling it pushes back on TCP.
import Foundation
import Security

/// The verified listener answered the upgrade with something other than a valid 101. The backend's close before
/// accept is an HTTP 403 (W-005); what a status means is each client's rule.
struct WebSocketUpgradeRejected: Error {
    let status: Int
    let underlying: any Error
}

/// Proof of life for a ping watchdog. Silence only counts while the reader is waiting for bytes: a reader parked
/// by backpressure has the pong queued behind frames it has not read, which says nothing about the server.
final class SocketLiveness: @unchecked Sendable {
    private let lock = NSLock()
    private var readingSince: ContinuousClock.Instant?
    private var pingSince: ContinuousClock.Instant?

    func willRead() { lock.withLock { readingSince = ContinuousClock.now } }
    /// Anything received is as good as a pong.
    func didRead() { lock.withLock { readingSince = nil; pingSince = nil } }
    func pinged() { lock.withLock { if pingSince == nil { pingSince = ContinuousClock.now } } }
    func ponged() { lock.withLock { pingSince = nil } }

    /// A ping has been unanswered for `deadline` of uninterrupted waiting.
    func isDead(after deadline: Duration) -> Bool {
        lock.withLock {
            guard let readingSince, let pingSince else { return false }
            return ContinuousClock.now - max(readingSince, pingSince) >= deadline
        }
    }
}

actor LoopbackWebSocketSession: MSEWebSocketSession {
    /// RFC 6455 5.5.
    private static let maxControlPayload = 125
    /// Bounds the work one message can cost (a flood of empty continuation frames otherwise never ends).
    private static let maxFragments = 65_536
    private static let readChunk = 64 * 1024

    private let transport: any LoopbackTransport
    private let maximumMessageSize: Int
    private let liveness: SocketLiveness?
    private var buffer: Data
    /// Bytes of `buffer` already parsed; the buffer is compacted now and then, not copied per frame.
    private var cursor = 0
    private var closed = false
    private var fragmentedOpcode: UInt8?
    private var fragmentedPayload = Data()
    private var fragments = 0

    private init(transport: any LoopbackTransport, maximumMessageSize: Int, initial: Data, liveness: SocketLiveness?) {
        self.transport = transport
        self.maximumMessageSize = maximumMessageSize
        self.buffer = initial
        self.liveness = liveness
    }

    /// Hello, then the upgrade on that same connection (AC-029). `timeout` bounds both, so a listener that never
    /// answers the upgrade cannot hang the caller.
    static func open(
        connection: VerifiedConnection,
        path: String,
        cookie: String?,
        maximumMessageSize: Int,
        timeout: Duration,
        liveness: SocketLiveness? = nil
    ) async throws -> LoopbackWebSocketSession {
        let socket = LoopbackWebSocket(connection: connection)
        let upgraded = try await MSEClient.withDeadline(timeout) {
            try await socket.upgrade(path: path, cookie: cookie)
        }

        do {
            try LoopbackWebSocket.validateUpgradeResponse(
                upgraded.response,
                wsKey: upgraded.wsKey,
                port: connection.port
            )
        } catch {
            await upgraded.transport.close()
            throw WebSocketUpgradeRejected(status: upgraded.response.status, underlying: error)
        }
        return LoopbackWebSocketSession(
            transport: upgraded.transport,
            maximumMessageSize: maximumMessageSize,
            initial: upgraded.response.body,
            liveness: liveness
        )
    }

    func sendText(_ text: String) async throws {
        guard !closed else { throw VerifiedConnectionError.connectionClosed }
        try await sendFrame(opcode: 0x1, payload: Data(text.utf8))
    }

    func ping() async throws {
        guard !closed else { throw VerifiedConnectionError.connectionClosed }
        try await sendFrame(opcode: 0x9, payload: Data())
    }

    /// Drops the connection without a close frame: for a peer that has stopped answering.
    func abort() async {
        closed = true
        await transport.close()
    }

    func receive() async throws -> MSEWireMessage {
        while !closed {
            guard let frame = try await readNextFrame() else {
                return .closed(code: 1006, reason: "unexpected eof")
            }
            // RFC 6455 5.4 and 5.5: control frames are short and whole; a message's frames are not interleaved.
            if frame.opcode >= 0x8, !frame.fin || frame.payload.count > Self.maxControlPayload {
                return await reject(1002, "fragmented or oversized control frame")
            }
            if frame.opcode == 0x1 || frame.opcode == 0x2, fragmentedOpcode != nil {
                return await reject(1002, "new data frame inside a fragmented message")
            }

            switch frame.opcode {
            case 0x0: // continuation
                guard let baseOpcode = fragmentedOpcode else {
                    return await reject(1002, "unexpected continuation frame")
                }
                fragments += 1
                guard fragmentedPayload.count + frame.payload.count <= maximumMessageSize,
                      fragments <= Self.maxFragments else {
                    return await reject(1009, "message too large")
                }
                fragmentedPayload.append(frame.payload)
                if frame.fin {
                    let complete = fragmentedPayload
                    fragmentedPayload = Data()
                    fragmentedOpcode = nil
                    if baseOpcode == 0x1 {
                        return .text(String(decoding: complete, as: UTF8.self))
                    }
                    return .binary(complete)
                }
            case 0x1, 0x2: // text, binary
                if frame.fin {
                    return frame.opcode == 0x1
                        ? .text(String(decoding: frame.payload, as: UTF8.self))
                        : .binary(frame.payload)
                }
                fragmentedOpcode = frame.opcode
                fragmentedPayload = frame.payload
                fragments = 0
            case 0x8: // close
                var code: UInt16?
                var reason = ""
                if frame.payload.count >= 2 {
                    let b = frame.payload.startIndex
                    code = (UInt16(frame.payload[b]) << 8) | UInt16(frame.payload[b + 1])
                    reason = String(decoding: frame.payload[(b + 2)...], as: UTF8.self)
                }
                await sendClose(Data(frame.payload.prefix(2)))
                return .closed(code: code, reason: reason)
            case 0x9: // ping
                // bounded: a peer that stopped reading must not park the reader in the send
                let payload = frame.payload
                try await MSEClient.withDeadline(MSEClient.sendTimeout) {
                    try await self.sendFrame(opcode: 0xA, payload: payload)
                }
            case 0xA: // pong
                continue
            default:
                return await reject(1002, "unsupported opcode \(frame.opcode)")
            }
        }
        return .closed(code: 1000, reason: "closed")
    }

    /// Always releases the socket, also after the peer closed first.
    func close() async {
        if !closed {
            await sendClose(Data([0x03, 0xE8]))
        }
        await transport.close()
    }

    /// Ends the session over a protocol violation.
    private func reject(_ code: UInt16, _ reason: String) async -> MSEWireMessage {
        await sendClose(Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
        return .closed(code: code, reason: reason)
    }

    /// Bounded: a peer that stopped reading must not hold the close.
    private func sendClose(_ payload: Data) async {
        closed = true
        try? await MSEClient.withDeadline(MSEClient.sendTimeout) {
            try await self.sendFrame(opcode: 0x8, payload: payload)
        }
    }

    private struct RawWSFrame {
        let fin: Bool
        let opcode: UInt8
        let payload: Data
    }

    private func ensureBytes(_ count: Int) async throws -> Bool {
        while buffer.count - cursor < count {
            liveness?.willRead()
            let missing = count - (buffer.count - cursor)
            let chunk = try await transport.receive(maximumLength: max(Self.readChunk, min(missing, 1024 * 1024)))
            if chunk.isEmpty {
                return false
            }
            liveness?.didRead()
            buffer.append(chunk)
        }
        return true
    }

    private func consume(_ count: Int) -> Data {
        let start = buffer.startIndex + cursor
        let out = Data(buffer[start ..< start + count])
        cursor += count
        if cursor == buffer.count {
            buffer = Data()
            cursor = 0
        } else if cursor >= Self.readChunk, cursor >= buffer.count - cursor {
            buffer = Data(buffer[(buffer.startIndex + cursor)...])
            cursor = 0
        }
        return out
    }

    private func readNextFrame() async throws -> RawWSFrame? {
        guard try await ensureBytes(2) else { return nil }
        let head = consume(2)
        let b0 = head[head.startIndex]
        let b1 = head[head.startIndex + 1]

        let fin = (b0 & 0x80) != 0
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        let len7 = UInt64(b1 & 0x7F)

        var payloadLen64 = len7
        if len7 >= 126 {
            let width = len7 == 126 ? 2 : 8
            guard try await ensureBytes(width) else { return nil }
            payloadLen64 = consume(width).reduce(0) { ($0 << 8) | UInt64($1) }
        }

        guard payloadLen64 <= UInt64(maximumMessageSize) else {
            throw VerifiedConnectionError.invalidRequest("WebSocket frame exceeds maximumMessageSize")
        }

        var maskKey: [UInt8]?
        if masked {
            guard try await ensureBytes(4) else { return nil }
            maskKey = Array(consume(4))
        }

        let payloadLen = Int(payloadLen64)
        guard try await ensureBytes(payloadLen) else { return nil }
        var payload = consume(payloadLen)
        if let maskKey {
            var bytes = Array(payload)
            for i in bytes.indices {
                bytes[i] ^= maskKey[i & 3]
            }
            payload = Data(bytes)
        }

        return RawWSFrame(fin: fin, opcode: opcode, payload: payload)
    }

    private func sendFrame(opcode: UInt8, payload: Data) async throws {
        var frame = Data()
        frame.append(0x80 | opcode) // FIN = 1

        let len = payload.count
        if len < 126 {
            frame.append(0x80 | UInt8(len))
        } else if len <= 0xFFFF {
            frame.append(0x80 | 126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(0x80 | 127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xFF))
            }
        }

        var mask = [UInt8](repeating: 0, count: 4)
        let status = SecRandomCopyBytes(kSecRandomDefault, 4, &mask)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        frame.append(contentsOf: mask)

        var masked = Array(payload)
        for i in masked.indices {
            masked[i] ^= mask[i & 3]
        }
        frame.append(contentsOf: masked)

        try await transport.send(frame)
    }
}
