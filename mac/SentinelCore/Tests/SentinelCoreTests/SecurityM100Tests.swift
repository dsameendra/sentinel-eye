// U-22 M100 follow-up tests:
// - M9: non-canonical unpadded base64url nonce (non-zero trailing unused low bits)
// - Go2rtcCredentials redaction across description, reflection, and dump

import Testing

@testable import SentinelCore

@Suite("SecurityM100: HelloProof non-canonical nonce")
struct SecurityM100HelloProofTests {
    @Test("rejects 43-char base64url nonce with non-zero trailing unused low bits")
    func rejectsNonCanonicalBase64URLNonce() throws {
        let secret = try AppSecret("AQgPFh0kKzI5QEdOVVxjanF4f4aNlJuiqbC3vsXM09o")
        let canonicalNonce = String(repeating: "A", count: 43)
        let nonCanonicalNonce = String(repeating: "A", count: 42) + "B"
        let server = HelloProof.Endpoint(host: "127.0.0.1", port: 18007)
        let client = HelloProof.Endpoint(host: "127.0.0.1", port: 54321)

        #expect(nonCanonicalNonce.count == 43)

        for purpose in HelloProof.Purpose.allCases {
            let canonicalProof = try HelloProof.compute(
                secret: secret,
                nonce: canonicalNonce,
                purpose: purpose,
                server: server,
                client: client
            )
            #expect(
                HelloProof.verify(
                    secret: secret,
                    nonce: canonicalNonce,
                    purpose: purpose,
                    server: server,
                    client: client,
                    proof: canonicalProof
                ),
                "canonical nonce should verify for \(purpose.rawValue)"
            )

            #expect(throws: (any Error).self, "compute must reject non-canonical nonce for \(purpose.rawValue)") {
                _ = try HelloProof.compute(
                    secret: secret,
                    nonce: nonCanonicalNonce,
                    purpose: purpose,
                    server: server,
                    client: client
                )
            }

            #expect(
                !HelloProof.verify(
                    secret: secret,
                    nonce: nonCanonicalNonce,
                    purpose: purpose,
                    server: server,
                    client: client,
                    proof: canonicalProof
                ),
                "verify must reject non-canonical nonce for \(purpose.rawValue) even with canonical proof"
            )
        }
    }
}

@Suite("SecurityM100: Go2rtcCredentials redaction")
struct SecurityM100Go2rtcCredentialsTests {
    @Test("description, reflection, and dump never contain apiPassword or rtspPassword")
    func redactedEverywhere() {
        let creds = Go2rtcCredentials.derive(secret: AppSecret.generate())
        #expect(!creds.apiPassword.isEmpty)
        #expect(!creds.rtspPassword.isEmpty)

        let described = String(describing: creds)
        #expect(!described.contains(creds.apiPassword))
        #expect(!described.contains(creds.rtspPassword))

        let reflected = String(reflecting: creds)
        #expect(!reflected.contains(creds.apiPassword))
        #expect(!reflected.contains(creds.rtspPassword))

        var dumped = ""
        dump(creds, to: &dumped)
        #expect(!dumped.contains(creds.apiPassword))
        #expect(!dumped.contains(creds.rtspPassword))
    }
}
