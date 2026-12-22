// U-60 targeted mutation-kill and red-team regression tests for ResetRunner.
// Covers M11 (control chars in validateUsername), M25 (case-insensitive flags in parseUsers),
// M30 (stdout scrubbing on resetPassword exit 0), M38 (stdout fallback on non-zero exit),
// and CRLF detection via unicodeScalars in validatePassword.

import Foundation
import Testing
@testable import SentinelCore

private let mutationTestConfig = ResetRunnerConfiguration(
    pythonPath: "/Applications/Sentinel Eye.app/Contents/Resources/python/bin/python3.14",
    launchPyPath: "/Applications/Sentinel Eye.app/Contents/Resources/launch.py",
    dataDirectoryPath: "/tmp/sentinel-scratch-data",
    timeoutSeconds: 15.0
)

private struct MutationStubAuthenticator: ResetUserAuthenticating {
    let outcome: ResetUserAuthOutcome
    func authenticate(reason: String) async -> ResetUserAuthOutcome {
        outcome
    }
}

private struct MutationStubProcessRunner: ResetProcessRunning {
    let handler: @Sendable (ResetProcessInvocation) throws -> ResetProcessResult
    func run(_ invocation: ResetProcessInvocation) async throws -> ResetProcessResult {
        try handler(invocation)
    }
}

@Suite("ResetRunner Mutation Kills (U-60)")
struct ResetRunnerMutationTests {

    @Test("M11: validateUsername rejects non-whitespace, non-NUL control characters", arguments: [
        "alice\u{0007}bob",
        "alice\u{001B}bob",
        "alice\u{007F}bob",
    ])
    func validateUsernameRejectsControlCharacters(username: String) {
        #expect(throws: ResetRunnerError.invalidUsername) {
            _ = try ResetRunner.validateUsername(username)
        }
    }

    @Test("M25: parseUsers matches 2FA and DISABLED flags case-insensitively")
    func parseUsersCaseInsensitiveFlags() {
        let accounts = ResetRunner.parseUsers("alice admin 2FA DISABLED\n")
        #expect(accounts == [
            ResetAccount(username: "alice", role: "admin", hasTwoFactor: true, isDisabled: true),
        ])
    }

    @Test("M30: resetPassword scrubs echoed password from stdout on exit 0")
    func resetPasswordScrubsStdoutOnSuccess() async throws {
        let secret = "Echoed!Secret#Pass-2026"
        let auth = MutationStubAuthenticator(outcome: .authenticated)
        let proc = MutationStubProcessRunner { _ in
            ResetProcessResult(exitCode: 0, stdout: "Password set to \(secret)\n", stderr: "")
        }
        let runner = ResetRunner(configuration: mutationTestConfig, authenticator: auth, processRunner: proc)

        let message = try await runner.resetPassword(
            username: "alice",
            newPassword: secret,
            confirmPassword: secret
        )
        #expect(message == "Password set to <redacted>")
        #expect(!message.contains(secret))
    }

    @Test("M38: non-zero exit with empty stderr falls back to trimmed stdout")
    func commandFailedFallsBackToTrimmedStdout() async {
        let auth = MutationStubAuthenticator(outcome: .authenticated)
        let proc = MutationStubProcessRunner { _ in
            ResetProcessResult(exitCode: 2, stdout: "user not found\n", stderr: "")
        }
        let runner = ResetRunner(configuration: mutationTestConfig, authenticator: auth, processRunner: proc)

        do {
            _ = try await runner.disableTwoFactor(username: "ghost")
            Issue.record("Expected commandFailed")
        } catch {
            if case let .commandFailed(exitCode, message) = error {
                #expect(exitCode == 2)
                #expect(message == "user not found")
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("CRLF red-team regression: validatePassword rejects CRLF via unicodeScalars")
    func validatePasswordRejectsCRLF() {
        let crlfPassword = "abcde\r\n12345"
        #expect(throws: ResetRunnerError.passwordContainsNewline) {
            _ = try ResetRunner.validatePassword(crlfPassword, confirm: crlfPassword)
        }
    }
}
