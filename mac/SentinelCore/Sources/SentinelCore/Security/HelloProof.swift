import CryptoKit
import Darwin
import Foundation
import Security

/// Validation errors thrown when computing a ``HelloProof`` v2 value.
public enum HelloProofError: Error, Equatable, Sendable {
    case invalidNonce
    case invalidHost
    case invalidPort
}

/// Channel-bound `sentinel-eye/app-hello/v2` proof generation and verification.
public enum HelloProof: Sendable {
    public enum Purpose: String, Sendable, CaseIterable {
        case http
        case ws
    }

    public struct Endpoint: Equatable, Sendable {
        public let host: String
        public let port: String

        public init(host: String, port: String) {
            self.host = host
            self.port = port
        }

        public init(host: String, port: Int) {
            self.host = host
            self.port = String(port)
        }
    }

    public static let label: String = "sentinel-eye/app-hello/v2"
    private static let nonceByteCount = 32
    private static let nonceEncodedLength = 43
    private static let proofLength = 43

    /// Generates 32 random bytes encoded as 43 unpadded base64url characters.
    public static func generateNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: nonceByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, nonceByteCount, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        return AppSecret.encodeBase64URLUnpadded(Data(bytes))
    }

    /// Computes the v2 HMAC-SHA256 channel-bound proof for the given secret, nonce, purpose, and endpoints.
    ///
    /// Key is the ASCII bytes of `secret.rawValue` (not base64-decoded). Nonce is decoded to its raw 32 bytes.
    /// Hosts are validated as IP literals only and normalized before hashing.
    public static func compute(
        secret: AppSecret,
        nonce: String,
        purpose: Purpose,
        server: Endpoint,
        client: Endpoint
    ) throws -> String {
        let nonceBytes = try decodeCanonicalNonce(nonce)
        let serverHost = try normalizeHost(server.host)
        let serverPort = try normalizePort(server.port)
        let clientHost = try normalizeHost(client.host)
        let clientPort = try normalizePort(client.port)

        let key = SymmetricKey(data: Data(secret.rawValue.utf8))
        var msg = Data(label.utf8)
        msg.append(0)
        msg.append(nonceBytes)
        msg.append(0)
        msg.append(contentsOf: purpose.rawValue.utf8)
        msg.append(0)
        msg.append(contentsOf: serverHost.utf8)
        msg.append(0)
        msg.append(contentsOf: serverPort.utf8)
        msg.append(0)
        msg.append(contentsOf: clientHost.utf8)
        msg.append(0)
        msg.append(contentsOf: clientPort.utf8)

        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
        return String(AppSecret.encodeBase64URLUnpadded(Data(mac)).prefix(proofLength))
    }

    /// Verifies a v2 proof using ``ConstantTime/equal(_:_:)``.
    ///
    /// Fails closed if either endpoint is `nil`, invalid, or if any input fails validation.
    public static func verify(
        secret: AppSecret,
        nonce: String,
        purpose: Purpose,
        server: Endpoint?,
        client: Endpoint?,
        proof: String
    ) -> Bool {
        guard let server, let client else {
            return false
        }
        guard let expected = try? compute(
            secret: secret,
            nonce: nonce,
            purpose: purpose,
            server: server,
            client: client
        ) else {
            return false
        }
        return ConstantTime.equal(expected, proof)
    }

    private static func decodeCanonicalNonce(_ nonce: String) throws -> Data {
        guard nonce.utf8.count == nonceEncodedLength,
              nonce.utf8.allSatisfy(AppSecret.isBase64URLByte)
        else {
            throw HelloProofError.invalidNonce
        }
        let standard = nonce
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="
        guard let decoded = Data(base64Encoded: standard),
              decoded.count == nonceByteCount,
              AppSecret.encodeBase64URLUnpadded(decoded) == nonce
        else {
            throw HelloProofError.invalidNonce
        }
        return decoded
    }

    private static func normalizeHost(_ raw: String) throws -> String {
        guard !raw.isEmpty else {
            throw HelloProofError.invalidHost
        }
        for byte in raw.utf8 {
            if byte <= 0x20 || byte == 0x7F || byte == 0x5B || byte == 0x5D {
                throw HelloProofError.invalidHost
            }
        }

        let addressPart: String
        let hadZone: Bool
        if let pctIndex = raw.firstIndex(of: "%") {
            let zonePart = raw[raw.index(after: pctIndex)...]
            guard !zonePart.isEmpty, !zonePart.contains("%") else {
                throw HelloProofError.invalidHost
            }
            addressPart = String(raw[..<pctIndex])
            hadZone = true
        } else {
            addressPart = raw
            hadZone = false
        }

        guard !addressPart.isEmpty else {
            throw HelloProofError.invalidHost
        }

        // Strict IPv4 literal check: 4 decimal octets, no leading zeros, each 0...255.
        // Zone IDs are only valid on IPv6 addresses.
        if let ipv4 = parseStrictIPv4(addressPart) {
            guard !hadZone else {
                throw HelloProofError.invalidHost
            }
            return ipv4
        }

        // Strict IPv6 literal check via inet_pton / inet_ntop (RFC 5952 lowercase compressed).
        let lower = addressPart.lowercased()
        var addr6 = in6_addr()
        let parseResult = lower.withCString { cStr in
            inet_pton(AF_INET6, cStr, &addr6)
        }
        guard parseResult == 1 else {
            throw HelloProofError.invalidHost
        }

        // Unmap IPv4-mapped IPv6 addresses (::ffff:a.b.c.d) to dotted IPv4.
        let octets = withUnsafeBytes(of: &addr6) { Array($0) }
        if octets.count == 16,
           octets[0..<10].allSatisfy({ $0 == 0 }),
           octets[10] == 0xFF,
           octets[11] == 0xFF
        {
            return "\(octets[12]).\(octets[13]).\(octets[14]).\(octets[15])"
        }

        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let formatted = buffer.withUnsafeMutableBufferPointer { buf -> String? in
            guard let ptr = inet_ntop(AF_INET6, &addr6, buf.baseAddress, socklen_t(INET6_ADDRSTRLEN)) else {
                return nil
            }
            return String(cString: ptr).lowercased()
        }
        guard let formatted else {
            throw HelloProofError.invalidHost
        }
        return formatted
    }

    private static func parseStrictIPv4(_ s: String) -> String? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        for part in parts {
            guard !part.isEmpty, part.utf8.count <= 3 else { return nil }
            guard part.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            if part.count > 1 && part.first == "0" {
                return nil
            }
            guard let value = Int(part), (0...255).contains(value) else { return nil }
        }
        return s
    }

    private static func normalizePort(_ raw: String) throws -> String {
        guard !raw.isEmpty else {
            throw HelloProofError.invalidPort
        }
        guard raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            throw HelloProofError.invalidPort
        }
        guard raw.first != "0" else {
            throw HelloProofError.invalidPort
        }
        guard let value = Int(raw), (1...65535).contains(value) else {
            throw HelloProofError.invalidPort
        }
        return String(value)
    }
}
