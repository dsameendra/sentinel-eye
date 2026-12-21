// U-22 / SEC-a / SEC-a2 / AC-007 / AC-012 / AC-020 / AC-025 (M100):
// Swift Security core tests: ConstantTime, AppSecret, Go2rtcCredentials, HelloProof v2.
//
// Public Swift API contract assumed in SentinelCore/Security/:
//
//   public enum ConstantTime: Sendable {
//       public static func equal(_ a: Data, _ b: Data) -> Bool
//       public static func equal(_ a: String, _ b: String) -> Bool
//   }
//
//   public enum AppSecretError: Error, Equatable, Sendable {
//       case tooShort
//       case invalidAlphabet
//   }
//
//   public final class AppSecret: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
//       public static func generate() -> AppSecret
//       public init(_ rawValue: String) throws
//       public var rawValue: String { get }
//       // Does NOT conform to Codable / Encodable / Decodable.
//       // description, debugDescription, customMirror NEVER expose rawValue.
//   }
//
//   public struct Go2rtcCredentials: Equatable, Sendable {
//       public let user: String
//       public let apiPassword: String
//       public let rtspPassword: String
//       public static func derive(secret: AppSecret) -> Go2rtcCredentials
//   }
//
//   public enum HelloProof: Sendable {
//       public enum Purpose: String, Sendable, CaseIterable {
//           case http
//           case ws
//       }
//       public struct Endpoint: Equatable, Sendable {
//           public let host: String
//           public let port: String
//           public init(host: String, port: String)
//           public init(host: String, port: Int)
//       }
//       public static let label: String // "sentinel-eye/app-hello/v2"
//       public static func generateNonce() -> String
//       public static func compute(
//           secret: AppSecret,
//           nonce: String,
//           purpose: Purpose,
//           server: Endpoint,
//           client: Endpoint
//       ) throws -> String
//       public static func verify(
//           secret: AppSecret,
//           nonce: String,
//           purpose: Purpose,
//           server: Endpoint?,
//           client: Endpoint?,
//           proof: String
//       ) -> Bool
//   }

import CryptoKit
import Foundation
import Testing

@testable import SentinelCore

private func repoRootURL() -> URL {
    // mac/SentinelCore/Tests/SentinelCoreTests/SecurityTests.swift -> repo root (5 levels up)
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // SentinelCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // SentinelCore
        .deletingLastPathComponent() // mac
        .deletingLastPathComponent() // repo root
}

private func isBase64URL(_ s: String) -> Bool {
    !s.isEmpty && s.utf8.allSatisfy { byte in
        (byte >= 0x41 && byte <= 0x5A) // A-Z
            || (byte >= 0x61 && byte <= 0x7A) // a-z
            || (byte >= 0x30 && byte <= 0x39) // 0-9
            || byte == 0x2D // -
            || byte == 0x5F // _
    }
}

private func decodeBase64URLUnpadded(_ s: String) -> Data? {
    guard isBase64URL(s) else { return nil }
    var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let rem = b64.count % 4
    if rem != 0 {
        b64.append(String(repeating: "=", count: 4 - rem))
    }
    return Data(base64Encoded: b64)
}

private func computeV1ProofForNegativeTest(secret: String, nonce: String, purpose: String) -> String {
    let key = SymmetricKey(data: Data(secret.utf8))
    let nonceBytes = decodeBase64URLUnpadded(nonce) ?? Data()
    var msg = Data("sentinel-eye/app-hello/v1".utf8)
    msg.append(0)
    msg.append(nonceBytes)
    msg.append(0)
    msg.append(contentsOf: purpose.utf8)
    let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
    let b64 = Data(mac).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return String(b64.prefix(43))
}

// MARK: - JSON Vector Types

private struct HelloVectorFile: Decodable {
    let version: Int
    let label: String
    let vectors: [HelloVector]
    let rejects: [HelloReject]
}

private struct HelloEndpointJSON: Decodable {
    let host: String
    let port: String

    enum CodingKeys: String, CodingKey {
        case host
        case port
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.host = try c.decode(String.self, forKey: .host)
        if let intPort = try? c.decode(Int.self, forKey: .port) {
            self.port = String(intPort)
        } else {
            self.port = try c.decode(String.self, forKey: .port)
        }
    }

    func toEndpoint() -> HelloProof.Endpoint {
        HelloProof.Endpoint(host: host, port: port)
    }
}

private struct HelloVector: Decodable {
    let name: String
    let secret: String
    let nonce: String
    let purpose: String
    let server: HelloEndpointJSON
    let client: HelloEndpointJSON
    let fields: [String]
    let proof: String
}

private struct HelloReject: Decodable {
    let name: String
    let server: HelloEndpointJSON?
    let client: HelloEndpointJSON?
}

private struct Go2rtcCredsFile: Decodable {
    let user: String
    let password_length: Int
    let vectors: [Go2rtcCredsVector]
}

private struct Go2rtcCredsVector: Decodable {
    let name: String
    let secret: String
    let api_user: String
    let api_password: String
    let rtsp_user: String
    let rtsp_password: String
}

private func loadJSON<T: Decodable>(_ relativePath: String, as type: T.Type) throws -> T {
    let url = repoRootURL().appendingPathComponent(relativePath)
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(T.self, from: data)
}

// MARK: - ConstantTime

@Suite("Security: ConstantTime")
struct ConstantTimeTests {
    @Test("equal bytes and strings return true")
    func equalValues() {
        #expect(ConstantTime.equal(Data([0x01, 0x02, 0x03, 0xFF]), Data([0x01, 0x02, 0x03, 0xFF])))
        #expect(ConstantTime.equal("sentinel-eye", "sentinel-eye"))
    }

    @Test("empty inputs are equal")
    func emptyValues() {
        #expect(ConstantTime.equal(Data(), Data()))
        #expect(ConstantTime.equal("", ""))
    }

    @Test("unequal first byte returns false")
    func unequalFirstByte() {
        #expect(!ConstantTime.equal(Data([0x00, 0x02, 0x03, 0x04]), Data([0x01, 0x02, 0x03, 0x04])))
        #expect(!ConstantTime.equal("aXYZ", "bXYZ"))
    }

    @Test("unequal last byte returns false")
    func unequalLastByte() {
        #expect(!ConstantTime.equal(Data([0x01, 0x02, 0x03, 0x04]), Data([0x01, 0x02, 0x03, 0x05])))
        #expect(!ConstantTime.equal("XYZa", "XYZb"))
    }

    @Test("different lengths return false")
    func differentLengths() {
        #expect(!ConstantTime.equal(Data([0x01, 0x02, 0x03]), Data([0x01, 0x02, 0x03, 0x04])))
        #expect(!ConstantTime.equal(Data([0x01, 0x02, 0x03, 0x04]), Data([0x01, 0x02, 0x03])))
        #expect(!ConstantTime.equal(Data(), Data([0x00])))
        #expect(!ConstantTime.equal("abc", "abcd"))
        #expect(!ConstantTime.equal("abcd", "abc"))
    }
}

// MARK: - AppSecret

@Suite("Security: AppSecret")
struct AppSecretTests {
    @Test("generate produces 43 base64url characters")
    func generatedShape() {
        let s = AppSecret.generate()
        #expect(s.rawValue.count == 43)
        #expect(isBase64URL(s.rawValue))
    }

    @Test("two generated secrets differ")
    func generatedDistinct() {
        let a = AppSecret.generate()
        let b = AppSecret.generate()
        #expect(a.rawValue != b.rawValue)
    }

    @Test("description, reflection, and dump never contain the secret value")
    func redactedEverywhere() {
        let s = AppSecret.generate()
        let raw = s.rawValue
        #expect(!String(describing: s).contains(raw))
        #expect(!String(reflecting: s).contains(raw))
        var dumped = ""
        dump(s, to: &dumped)
        #expect(!dumped.contains(raw))
    }

    @Test("rejects secrets shorter than 32 characters")
    func rejectsTooShort() {
        #expect(throws: (any Error).self) {
            _ = try AppSecret("")
        }
        #expect(throws: (any Error).self) {
            _ = try AppSecret(String(repeating: "a", count: 31))
        }
    }

    @Test("accepts 32-character valid base64url secret")
    func acceptsMinLength() throws {
        let valid = String(repeating: "A", count: 32)
        let s = try AppSecret(valid)
        #expect(s.rawValue == valid)
    }

    @Test("rejects invalid alphabet characters")
    func rejectsInvalidAlphabet() {
        let base = String(repeating: "A", count: 42)
        for bad in ["+", "/", "=", " ", "\n", "\t", "\r", ":", "."] {
            #expect(throws: (any Error).self, "expected rejection for \(bad.debugDescription)") {
                _ = try AppSecret(base + bad)
            }
        }
    }

    @Test("does not conform to Codable, Encodable, or Decodable")
    func notCodable() {
        let s = AppSecret.generate()
        #expect(!((s as Any) is Encodable))
        #expect(!((s as Any) is Decodable))
        #expect(!(AppSecret.self is Codable.Type))
        #expect(!(AppSecret.self is Encodable.Type))
        #expect(!(AppSecret.self is Decodable.Type))
    }
}

// MARK: - Go2rtcCredentials

@Suite("Security: Go2rtcCredentials")
struct Go2rtcCredentialsTests {
    @Test("matches all shared vectors in tools/vectors/go2rtc_creds.json")
    func sharedVectors() throws {
        let file = try loadJSON("tools/vectors/go2rtc_creds.json", as: Go2rtcCredsFile.self)
        #expect(file.vectors.count == 3)

        var derivedByName: [String: Go2rtcCredentials] = [:]
        for vec in file.vectors {
            let secret = try AppSecret(vec.secret)
            let creds = Go2rtcCredentials.derive(secret: secret)
            #expect(creds.user == "sentinel", "\(vec.name) user")
            #expect(creds.user == vec.api_user, "\(vec.name) api_user")
            #expect(creds.user == vec.rtsp_user, "\(vec.name) rtsp_user")
            #expect(creds.apiPassword == vec.api_password, "\(vec.name) apiPassword")
            #expect(creds.rtspPassword == vec.rtsp_password, "\(vec.name) rtspPassword")
            #expect(creds.apiPassword.count == file.password_length, "\(vec.name) apiPassword length")
            #expect(creds.rtspPassword.count == file.password_length, "\(vec.name) rtspPassword length")
            #expect(creds.apiPassword != creds.rtspPassword, "\(vec.name) api != rtsp")
            derivedByName[vec.name] = creds
        }

        // Changing one character of the secret (v1 -> v3) changes both passwords.
        let v1 = try #require(derivedByName["v1-contains-dash-and-underscore"])
        let v3 = try #require(derivedByName["v3-one-char-changed-from-v1"])
        #expect(v1.apiPassword != v3.apiPassword)
        #expect(v1.rtspPassword != v3.rtspPassword)
    }
}

// MARK: - HelloProof v2

@Suite("Security: HelloProof")
struct HelloProofTests {
    @Test("label is sentinel-eye/app-hello/v2")
    func labelMatchesV2() {
        #expect(HelloProof.label == "sentinel-eye/app-hello/v2")
    }

    @Test("matches all 13 positive vectors in tools/vectors/hello.json")
    func positiveVectors() throws {
        let file = try loadJSON("tools/vectors/hello.json", as: HelloVectorFile.self)
        #expect(file.version == 2)
        #expect(file.label == HelloProof.label)
        #expect(file.vectors.count == 13)

        for vec in file.vectors {
            let secret = try AppSecret(vec.secret)
            let purpose = try #require(HelloProof.Purpose(rawValue: vec.purpose), "\(vec.name) purpose")
            let server = vec.server.toEndpoint()
            let client = vec.client.toEndpoint()

            let proof = try HelloProof.compute(
                secret: secret,
                nonce: vec.nonce,
                purpose: purpose,
                server: server,
                client: client
            )
            #expect(proof == vec.proof, "\(vec.name) compute")
            #expect(
                HelloProof.verify(
                    secret: secret,
                    nonce: vec.nonce,
                    purpose: purpose,
                    server: server,
                    client: client,
                    proof: vec.proof
                ),
                "\(vec.name) verify"
            )
        }
    }

    @Test("rejects all reject vectors in tools/vectors/hello.json")
    func rejectVectors() throws {
        let file = try loadJSON("tools/vectors/hello.json", as: HelloVectorFile.self)
        #expect(!file.rejects.isEmpty)

        let secret = try AppSecret("AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o")
        let nonce = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

        for rej in file.rejects {
            let server = rej.server?.toEndpoint()
            let client = rej.client?.toEndpoint()

            #expect(
                !HelloProof.verify(
                    secret: secret,
                    nonce: nonce,
                    purpose: .http,
                    server: server,
                    client: client,
                    proof: "FUs327lFjOcy4olLDAKNZY-noXI2SFBy3u1eO7kyXnY"
                ),
                "\(rej.name) verify must reject"
            )

            if let server, let client {
                #expect(throws: (any Error).self, "\(rej.name) compute must throw") {
                    _ = try HelloProof.compute(
                        secret: secret,
                        nonce: nonce,
                        purpose: .http,
                        server: server,
                        client: client
                    )
                }
            }
        }
    }

    @Test("generateNonce produces 32 random bytes as 43 unpadded base64url chars and 100 are distinct")
    func nonceGeneration() {
        var seen = Set<String>()
        for i in 0..<100 {
            let nonce = HelloProof.generateNonce()
            #expect(nonce.count == 43, "nonce \(i) length")
            #expect(!nonce.contains("="), "nonce \(i) must not contain '='")
            #expect(!nonce.contains("+"), "nonce \(i) must not contain '+'")
            #expect(!nonce.contains("/"), "nonce \(i) must not contain '/'")
            #expect(isBase64URL(nonce), "nonce \(i) base64url alphabet")
            let decoded = decodeBase64URLUnpadded(nonce)
            #expect(decoded?.count == 32, "nonce \(i) decoded byte count")
            seen.insert(nonce)
        }
        #expect(seen.count == 100)
    }

    @Test("verify rejects wrong, truncated, empty, v1-label, wrong-purpose, wrong-nonce, swapped endpoints")
    func verifyRejectsTampering() throws {
        let secret = try AppSecret("AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o")
        let nonce = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        let otherNonce = "__________________________________________8"
        let server = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
        let client = HelloProof.Endpoint(host: "127.0.0.1", port: 54321)

        let valid = try HelloProof.compute(
            secret: secret,
            nonce: nonce,
            purpose: .http,
            server: server,
            client: client
        )
        #expect(
            HelloProof.verify(
                secret: secret,
                nonce: nonce,
                purpose: .http,
                server: server,
                client: client,
                proof: valid
            )
        )

        // Wrong proof (last char flipped)
        let flippedChar = valid.last == "A" ? "B" : "A"
        let wrongProof = String(valid.dropLast()) + flippedChar
        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .http, server: server, client: client, proof: wrongProof))

        // Truncated proof
        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .http, server: server, client: client, proof: String(valid.dropLast())))

        // Empty proof
        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .http, server: server, client: client, proof: ""))

        // v1-label proof
        let v1Proof = computeV1ProofForNegativeTest(secret: secret.rawValue, nonce: nonce, purpose: "http")
        #expect(v1Proof != valid)
        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .http, server: server, client: client, proof: v1Proof))

        // Wrong purpose
        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .ws, server: server, client: client, proof: valid))

        // Wrong nonce
        #expect(!HelloProof.verify(secret: secret, nonce: otherNonce, purpose: .http, server: server, client: client, proof: valid))

        // Swapped server / client endpoints
        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .http, server: client, client: server, proof: valid))
    }

    @Test("nil or empty local endpoint fails closed")
    func nilOrEmptyLocalEndpointFailsClosed() throws {
        let secret = try AppSecret("AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o")
        let nonce = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        let server = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
        let validProof = "FUs327lFjOcy4olLDAKNZY-noXI2SFBy3u1eO7kyXnY"

        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .http, server: server, client: nil, proof: validProof))
        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .http, server: server, client: HelloProof.Endpoint(host: "", port: "54321"), proof: validProof))
        #expect(!HelloProof.verify(secret: secret, nonce: nonce, purpose: .http, server: server, client: HelloProof.Endpoint(host: "127.0.0.1", port: ""), proof: validProof))
    }
}

// MARK: - Static Lint

@Suite("Security: Static lint")
struct SecurityStaticLintTests {
    @Test("no memcmp( outside ConstantTime.swift in Sources/SentinelCore/Security")
    func noMemcmpOutsideConstantTime() throws {
        let securityDir = repoRootURL()
            .appendingPathComponent("mac/SentinelCore/Sources/SentinelCore/Security")
        let fm = FileManager.default
        guard fm.fileExists(atPath: securityDir.path) else {
            Issue.record("Expected Security source directory to exist at \(securityDir.path)")
            return
        }

        let files = try fm.contentsOfDirectory(
            at: securityDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        .filter { $0.pathExtension == "swift" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for file in files where file.lastPathComponent != "ConstantTime.swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(
                !source.contains("memcmp("),
                "Found forbidden memcmp( in \(file.lastPathComponent); use ConstantTime.equal instead"
            )
        }
    }
}
