import Foundation

/// HTTP/1.1 request sent over a ``VerifiedConnection``.
public struct LoopbackHTTPRequest: Equatable, Sendable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data?

    public init(
        method: String = "GET",
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil
    ) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

/// HTTP/1.1 response received over a ``VerifiedConnection``.
public struct LoopbackHTTPResponse: Equatable, Sendable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// HTTP/1.1 client that only sends credentials over a ``VerifiedConnection``.
public final class LoopbackHTTP: Sendable {
    public let connection: VerifiedConnection

    public init(connection: VerifiedConnection) {
        self.connection = connection
    }

    public func send(
        _ request: LoopbackHTTPRequest,
        appSecretHeader: Bool = true,
        cookie: String? = nil
    ) async throws -> LoopbackHTTPResponse {
        // Validate request fields before touching the network or acquiring a lease.
        let wire = try Self.serialize(
            request: request,
            host: connection.host,
            port: connection.port,
            secret: appSecretHeader ? connection.secret : nil,
            cookie: cookie
        )

        return try await connection.withHTTPLease { transport in
            do {
                try await transport.send(wire)
                return try await HTTPWireParser.readResponse(from: transport, port: connection.port)
            } catch {
                await connection.invalidate(transport)
                throw error
            }
        }
    }

    /// `send` on a connection of its own, verified the same way. For answers that take long: the shared keep-alive
    /// connection serialises every request made on it.
    public func sendOnOwnConnection(
        _ request: LoopbackHTTPRequest,
        cookie: String? = nil
    ) async throws -> LoopbackHTTPResponse {
        try await onOwnConnection(request, cookie: cookie) { transport in
            try await HTTPWireParser.readResponse(from: transport, port: connection.port)
        }
    }

    /// A GET whose 200 body goes to `file` as it arrives, with no size limit. Other answers are read as usual.
    /// The whole may take any time, but silence longer than `idleTimeout` ends it.
    func download(
        _ request: LoopbackHTTPRequest,
        cookie: String?,
        to file: DownloadFile,
        idleTimeout: Duration = .seconds(30)
    ) async throws -> LoopbackHTTPResponse {
        try await onOwnConnection(request, cookie: cookie) { transport in
            try await HTTPWireParser.streamResponse(
                from: IdleLimitedTransport(transport, timeout: idleTimeout), port: connection.port, to: file.append
            )
        }
    }

    private func onOwnConnection(
        _ request: LoopbackHTTPRequest,
        cookie: String?,
        read: (any LoopbackTransport) async throws -> LoopbackHTTPResponse
    ) async throws -> LoopbackHTTPResponse {
        let wire = try Self.serialize(
            request: request,
            host: connection.host,
            port: connection.port,
            secret: connection.secret,
            cookie: cookie
        )
        try Task.checkCancellation()
        let transport = try await connection.verifyIndependentHTTPTransport()
        do {
            try await transport.send(wire)
            let response = try await read(transport)
            await transport.close()
            return response
        } catch {
            await transport.close()
            throw error
        }
    }

    static func cookieHeaderValue(from cookie: String?) -> String? {
        guard let cookie, !cookie.isEmpty else { return nil }
        if cookie.hasPrefix("se_session=") {
            return cookie
        }
        return "se_session=\(cookie)"
    }

    /// RFC 9110 `tchar` token check for header names (rejects empty, `:`, whitespace, control, non-ASCII).
    static func validateHeaderName(_ name: String) throws {
        let ok = !name.isEmpty && name.utf8.allSatisfy { b in
            switch b {
            case 0x30 ... 0x39, 0x41 ... 0x5A, 0x61 ... 0x7A: return true
            case UInt8(ascii: "!"), UInt8(ascii: "#"), UInt8(ascii: "$"), UInt8(ascii: "%"),
                 UInt8(ascii: "&"), UInt8(ascii: "'"), UInt8(ascii: "*"), UInt8(ascii: "+"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "^"), UInt8(ascii: "_"),
                 UInt8(ascii: "`"), UInt8(ascii: "|"), UInt8(ascii: "~"): return true
            default: return false
            }
        }
        if !ok { throw VerifiedConnectionError.invalidRequest("invalid header name") }
    }

    static func validateNoControlChars(_ value: String, field: String) throws {
        for b in value.utf8 where b < 0x20 || b == 0x7F {
            throw VerifiedConnectionError.invalidRequest("control character in \(field)")
        }
    }

    /// Rejects empty paths, control chars, space (`0x20`), `#` (`0x23`), DEL (`0x7F`), and non-ASCII bytes (`>= 0x80`).
    static func validateRequestTarget(_ path: String) throws {
        guard !path.isEmpty else {
            throw VerifiedConnectionError.invalidRequest("empty path")
        }
        for b in path.utf8 where b <= 0x20 || b == 0x23 || b == 0x7F || b >= 0x80 {
            throw VerifiedConnectionError.invalidRequest("invalid byte in path")
        }
    }

    private static func serialize(
        request: LoopbackHTTPRequest,
        host: String,
        port: UInt16,
        secret: AppSecret?,
        cookie: String?
    ) throws -> Data {
        try validateNoControlChars(host, field: "host")
        try validateNoControlChars(request.method, field: "method")
        guard !request.method.isEmpty else {
            throw VerifiedConnectionError.invalidRequest("empty method")
        }
        try validateRequestTarget(request.path)
        if let cookie {
            try validateNoControlChars(cookie, field: "cookie")
        }

        let hostHeader = VerifiedConnection.hostHeaderValue(host: host, port: port)
        var lines = [
            "\(request.method) \(request.path) HTTP/1.1",
            "Host: \(hostHeader)",
        ]

        let suppressed: Set<String> = [
            "host",
            "origin",
            "referer",
            "x-sentinel-app",
            "cookie",
            "content-length",
            "transfer-encoding",
        ]
        for (rawKey, value) in request.headers {
            try validateNoControlChars(rawKey, field: "header key")
            try validateNoControlChars(value, field: "header value")
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespaces)
            try validateHeaderName(trimmedKey)
            if suppressed.contains(trimmedKey.lowercased()) {
                continue
            }
            lines.append("\(trimmedKey): \(value)")
        }

        if let secret {
            lines.append("X-Sentinel-App: \(secret.rawValue)")
        }
        if let cookieValue = cookieHeaderValue(from: cookie) {
            lines.append("Cookie: \(cookieValue)")
        }
        if let body = request.body, !body.isEmpty {
            lines.append("Content-Length: \(body.count)")
        }

        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body = request.body, !body.isEmpty {
            data.append(body)
        }
        return data
    }
}

/// Minimal, strictly bounded HTTP/1.1 response parser shared by `VerifiedConnection`,
/// `LoopbackHTTP`, and `LoopbackWebSocket`.
enum HTTPWireParser {
    static let defaultMaxBodyBytes = 64 * 1024 * 1024
    private static let maxErrorBodyBytes = 64 * 1024
    private static let headerTerminator = Data("\r\n\r\n".utf8)
    private static let maxHeaderBytes = 64 * 1024
    private static let maxChunkLineBytes = 4 * 1024
    private static let maxTrailerBytes = 16 * 1024
    private static let readChunkSize = 64 * 1024

    private struct Head {
        let status: Int
        let headers: [String: String]
        let lowerHeaders: [String: String]
        let contentLength: Int?
        /// Body bytes that arrived with the head.
        let body: Data
    }

    private static func readHead(
        from transport: any LoopbackTransport,
        port: UInt16,
        maxBodyBytes: Int
    ) async throws -> Head {
        var buffer = Data()

        let headerEnd: Range<Data.Index>
        while true {
            if let range = buffer.range(of: headerTerminator) {
                headerEnd = range
                break
            }
            if buffer.count > maxHeaderBytes {
                throw VerifiedConnectionError.unverified(port: port, reason: "response headers too large")
            }
            let chunk = try await transport.receive(maximumLength: readChunkSize)
            if chunk.isEmpty {
                throw VerifiedConnectionError.connectionClosed
            }
            buffer.append(chunk)
        }

        let headerData = buffer[..<headerEnd.lowerBound]
        let body = Data(buffer[headerEnd.upperBound...])
        let headerText = String(decoding: headerData, as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw VerifiedConnectionError.unverified(port: port, reason: "empty HTTP status line")
        }

        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2,
              statusParts[0].hasPrefix("HTTP/"),
              let status = Int(statusParts[1])
        else {
            throw VerifiedConnectionError.unverified(port: port, reason: "malformed HTTP status line")
        }

        var headers: [String: String] = [:]
        var lowerHeaders: [String: String] = [:]
        var contentLengthValue: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let lowerKey = key.lowercased()
            if lowerKey == "content-length" {
                guard let parsed = parseStrictDecimalInt(value, maxValue: maxBodyBytes) else {
                    throw VerifiedConnectionError.unverified(port: port, reason: "invalid content-length")
                }
                if let existing = contentLengthValue, existing != parsed {
                    throw VerifiedConnectionError.unverified(port: port, reason: "mismatched content-length")
                }
                contentLengthValue = parsed
            }
            headers[key] = value
            lowerHeaders[lowerKey] = value
        }

        return Head(
            status: status,
            headers: headers,
            lowerHeaders: lowerHeaders,
            contentLength: contentLengthValue,
            body: body
        )
    }

    /// A 200 body is handed to `sink` in pieces. It needs a length, or a cut-off answer would look complete.
    static func streamResponse(
        from transport: any LoopbackTransport,
        port: UInt16,
        to sink: (Data) throws -> Void
    ) async throws -> LoopbackHTTPResponse {
        let head = try await readHead(from: transport, port: port, maxBodyBytes: .max)
        guard head.status == 200 else {
            // An error body is small; anything else is refused rather than buffered.
            let length = head.contentLength ?? 0
            guard length <= maxErrorBodyBytes else {
                throw VerifiedConnectionError.connectionClosed
            }
            var body = Data(head.body.prefix(length))
            while body.count < length {
                let chunk = try await transport.receive(maximumLength: length - body.count)
                if chunk.isEmpty { throw VerifiedConnectionError.connectionClosed }
                body.append(chunk.prefix(length - body.count))
            }
            return LoopbackHTTPResponse(status: head.status, headers: head.headers, body: body)
        }
        guard var remaining = head.contentLength, head.lowerHeaders["transfer-encoding"] == nil else {
            throw VerifiedConnectionError.connectionClosed
        }
        var chunk = head.body
        while true {
            let piece = chunk.prefix(remaining)
            if !piece.isEmpty { try sink(Data(piece)) }
            remaining -= piece.count
            if remaining == 0 { break }
            try Task.checkCancellation()
            chunk = try await transport.receive(maximumLength: min(readChunkSize, remaining))
            if chunk.isEmpty { throw VerifiedConnectionError.connectionClosed }
        }
        return LoopbackHTTPResponse(status: head.status, headers: head.headers)
    }

    static func readResponse(
        from transport: any LoopbackTransport,
        port: UInt16,
        maxBodyBytes: Int = defaultMaxBodyBytes
    ) async throws -> LoopbackHTTPResponse {
        let head = try await readHead(from: transport, port: port, maxBodyBytes: maxBodyBytes)
        let (status, headers, lowerHeaders) = (head.status, head.headers, head.lowerHeaders)
        let contentLengthValue = head.contentLength
        var body = head.body

        // After a 101 the bytes are no longer HTTP: hand back whatever arrived with the head so a WebSocket
        // reader does not lose the first frame.
        if status == 101 {
            return LoopbackHTTPResponse(status: status, headers: headers, body: body)
        }

        // Responses with no message body.
        if status == 204 || status == 304 || (100..<200).contains(status) {
            return LoopbackHTTPResponse(status: status, headers: headers, body: Data())
        }

        if let te = lowerHeaders["transfer-encoding"], te.lowercased().contains("chunked") {
            let decoded = try await readChunkedBody(
                initial: body,
                from: transport,
                port: port,
                maxBodyBytes: maxBodyBytes
            )
            return LoopbackHTTPResponse(status: status, headers: headers, body: decoded)
        }

        if let contentLength = contentLengthValue {
            if body.count > contentLength {
                body = Data(body.prefix(contentLength))
            }
            while body.count < contentLength {
                let remaining = contentLength - body.count
                let chunk = try await transport.receive(maximumLength: min(readChunkSize, remaining))
                if chunk.isEmpty {
                    throw VerifiedConnectionError.connectionClosed
                }
                if body.count + chunk.count > contentLength {
                    body.append(chunk.prefix(contentLength - body.count))
                } else {
                    body.append(chunk)
                }
            }
            return LoopbackHTTPResponse(status: status, headers: headers, body: body)
        }

        // Read until EOF when neither Transfer-Encoding nor Content-Length is specified.
        if body.count > maxBodyBytes {
            throw VerifiedConnectionError.unverified(port: port, reason: "response body too large")
        }
        while true {
            let chunk = try await transport.receive(maximumLength: readChunkSize)
            if chunk.isEmpty { break }
            let (newTotal, overflow) = body.count.addingReportingOverflow(chunk.count)
            guard !overflow, newTotal <= maxBodyBytes else {
                throw VerifiedConnectionError.unverified(port: port, reason: "response body too large")
            }
            body.append(chunk)
        }
        return LoopbackHTTPResponse(status: status, headers: headers, body: body)
    }

    private static func parseStrictDecimalInt(_ raw: String, maxValue: Int) -> Int? {
        guard !raw.isEmpty else { return nil }
        var acc = 0
        for byte in raw.utf8 {
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            let digit = Int(byte - 0x30)
            let (mul, mOv) = acc.multipliedReportingOverflow(by: 10)
            guard !mOv else { return nil }
            let (sum, aOv) = mul.addingReportingOverflow(digit)
            guard !aOv, sum <= maxValue else { return nil }
            acc = sum
        }
        return acc
    }

    private static func parseStrictHexChunkSize(_ raw: String, maxValue: Int) -> Int? {
        guard !raw.isEmpty else { return nil }
        var acc = 0
        for byte in raw.utf8 {
            let digit: Int
            if byte >= 0x30 && byte <= 0x39 {
                digit = Int(byte - 0x30)
            } else if byte >= 0x41 && byte <= 0x46 {
                digit = Int(byte - 0x41) + 10
            } else if byte >= 0x61 && byte <= 0x66 {
                digit = Int(byte - 0x61) + 10
            } else {
                return nil
            }
            let (mul, mOv) = acc.multipliedReportingOverflow(by: 16)
            guard !mOv else { return nil }
            let (sum, aOv) = mul.addingReportingOverflow(digit)
            guard !aOv, sum <= maxValue else { return nil }
            acc = sum
        }
        return acc
    }

    private static func readChunkedBody(
        initial: Data,
        from transport: any LoopbackTransport,
        port: UInt16,
        maxBodyBytes: Int
    ) async throws -> Data {
        var raw = initial
        var result = Data()
        let crlf = Data("\r\n".utf8)
        let crlfCrlf = Data("\r\n\r\n".utf8)

        while true {
            let lineRange: Range<Data.Index>
            while true {
                if let found = raw.range(of: crlf) {
                    lineRange = found
                    break
                }
                if raw.count > maxChunkLineBytes {
                    throw VerifiedConnectionError.unverified(port: port, reason: "chunk size line too large")
                }
                let chunk = try await transport.receive(maximumLength: readChunkSize)
                if chunk.isEmpty {
                    throw VerifiedConnectionError.connectionClosed
                }
                raw.append(chunk)
            }

            let sizeLine = String(decoding: raw[..<lineRange.lowerBound], as: UTF8.self)
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard let chunkSize = parseStrictHexChunkSize(hexPart, maxValue: maxBodyBytes) else {
                throw VerifiedConnectionError.unverified(port: port, reason: "invalid chunk size")
            }
            raw.removeSubrange(..<lineRange.upperBound)

            if chunkSize == 0 {
                // Consume the terminating CRLF (or optional trailer headers + CRLF CRLF)
                // so a reused keep-alive connection stays aligned at the next response boundary.
                while true {
                    if raw.starts(with: crlf) {
                        return result
                    }
                    if raw.range(of: crlfCrlf) != nil {
                        return result
                    }
                    if raw.count > maxTrailerBytes {
                        throw VerifiedConnectionError.unverified(port: port, reason: "chunk trailers too large")
                    }
                    let chunk = try await transport.receive(maximumLength: readChunkSize)
                    if chunk.isEmpty {
                        throw VerifiedConnectionError.connectionClosed
                    }
                    raw.append(chunk)
                }
            }

            let (newTotal, totalOverflow) = result.count.addingReportingOverflow(chunkSize)
            guard !totalOverflow, newTotal <= maxBodyBytes else {
                throw VerifiedConnectionError.unverified(port: port, reason: "chunked body too large")
            }

            let (needed, neededOverflow) = chunkSize.addingReportingOverflow(2)
            guard !neededOverflow else {
                throw VerifiedConnectionError.unverified(port: port, reason: "chunk size overflow")
            }

            while raw.count < needed {
                let chunk = try await transport.receive(maximumLength: min(readChunkSize, needed - raw.count))
                if chunk.isEmpty {
                    throw VerifiedConnectionError.connectionClosed
                }
                raw.append(chunk)
            }

            let payloadEnd = raw.index(raw.startIndex, offsetBy: chunkSize)
            let trailerEnd = raw.index(payloadEnd, offsetBy: 2)
            guard raw[payloadEnd..<trailerEnd] == crlf else {
                throw VerifiedConnectionError.unverified(port: port, reason: "missing chunk CRLF terminator")
            }

            result.append(raw[..<payloadEnd])
            raw.removeSubrange(..<trailerEnd)
        }
    }
}
