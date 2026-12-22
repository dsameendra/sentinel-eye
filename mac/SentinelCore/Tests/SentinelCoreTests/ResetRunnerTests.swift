// U-60 / AC-233 / AC-128 / NA-015 / B-010 / Q-9 (M100):
// Fail-first tests for ResetRunner (macOS user authentication gate + canonical launch.py argv/stdin split).
//
// Exact public Swift API contract expected in SentinelCore
// (mac/SentinelCore/Sources/SentinelCore/Account/ResetRunner.swift):
//
//   public enum ResetCommand: Equatable, Sendable {
//       case listUsers
//       case resetPassword(username: String)
//       case disableTwoFactor(username: String)
//       public var subcommand: String   // "list-users", "reset-password", "disable-2fa"
//       public var username: String?    // nil for .listUsers
//   }
//
//   public enum ResetUserAuthOutcome: Equatable, Sendable {
//       case authenticated
//       case cancelled
//       case failed(reason: String)
//   }
//
//   public protocol ResetUserAuthenticating: Sendable {
//       func authenticate(reason: String) async -> ResetUserAuthOutcome
//   }
//
//   public struct ResetProcessInvocation: Equatable, Sendable,
//       CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
//       public let executablePath: String
//       public let arguments: [String]
//       public let environment: [String: String]
//       public let stdin: String?
//       public let timeoutSeconds: Double
//       public init(
//           executablePath: String,
//           arguments: [String],
//           environment: [String: String],
//           stdin: String?,
//           timeoutSeconds: Double
//       )
//       // description, debugDescription, customMirror MUST redact stdin (never leak password).
//   }
//
//   public struct ResetProcessResult: Equatable, Sendable {
//       public let exitCode: Int32
//       public let stdout: String
//       public let stderr: String
//       public let timedOut: Bool
//       public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false)
//   }
//
//   public protocol ResetProcessRunning: Sendable {
//       func run(_ invocation: ResetProcessInvocation) async throws -> ResetProcessResult
//   }
//
//   public struct ResetAccount: Equatable, Sendable {
//       public let username: String
//       public let role: String
//       public let hasTwoFactor: Bool
//       public let isDisabled: Bool
//       public init(username: String, role: String, hasTwoFactor: Bool, isDisabled: Bool)
//   }
//
//   public enum ResetRunnerError: Error, Equatable, Sendable,
//       CustomStringConvertible, CustomDebugStringConvertible {
//       case authCancelled
//       case authFailed(reason: String)
//       case invalidUsername
//       case passwordTooShort(minimum: Int)
//       case passwordContainsNewline
//       case passwordMismatch
//       case timedOut
//       case commandFailed(exitCode: Int32, message: String)
//       case launchFailed(message: String)
//   }
//
//   public struct ResetRunnerConfiguration: Equatable, Sendable {
//       public static let defaultTimeoutSeconds: Double = 30.0
//       public static let minimumPasswordLength: Int = 10
//       public static let authScriptRelativePath: String = "app/auth.py"
//       public let pythonPath: String
//       public let launchPyPath: String
//       public let dataDirectoryPath: String
//       public let timeoutSeconds: Double
//       public init(
//           pythonPath: String,
//           launchPyPath: String,
//           dataDirectoryPath: String,
//           timeoutSeconds: Double = Self.defaultTimeoutSeconds
//       )
//   }
//
//   public struct ResetRunner: Sendable {
//       public let configuration: ResetRunnerConfiguration
//       public let authenticator: any ResetUserAuthenticating
//       public let processRunner: any ResetProcessRunning
//       public init(
//           configuration: ResetRunnerConfiguration,
//           authenticator: any ResetUserAuthenticating,
//           processRunner: any ResetProcessRunning
//       )
//       public static func validateUsername(_ username: String) throws(ResetRunnerError) -> String
//       public static func validatePassword(_ password: String, confirm: String) throws(ResetRunnerError) -> String
//       public func makeInvocation(command: ResetCommand, password: String? = nil) throws(ResetRunnerError) -> ResetProcessInvocation
//       public static func parseUsers(_ stdout: String) -> [ResetAccount]
//       public func listUsers(reason: String = "Authenticate to reset Sentinel Eye sign-in") async throws(ResetRunnerError) -> [ResetAccount]
//       public func resetPassword(
//           username: String,
//           newPassword: String,
//           confirmPassword: String,
//           reason: String = "Authenticate to reset Sentinel Eye sign-in"
//       ) async throws(ResetRunnerError) -> String
//       public func disableTwoFactor(
//           username: String,
//           reason: String = "Authenticate to reset Sentinel Eye sign-in"
//       ) async throws(ResetRunnerError) -> String
//   }

import Foundation
import Testing
@testable import SentinelCore

private let testConfig = ResetRunnerConfiguration(
    pythonPath: "/Applications/Sentinel Eye.app/Contents/Resources/python/bin/python3.14",
    launchPyPath: "/Applications/Sentinel Eye.app/Contents/Resources/launch.py",
    dataDirectoryPath: "/tmp/sentinel-scratch-data",
    timeoutSeconds: 15.0
)

private actor EventLog {
    private(set) var events: [String] = []
    func append(_ event: String) {
        events.append(event)
    }
}

private final class StubAuthenticator: ResetUserAuthenticating, @unchecked Sendable {
    private let lock = NSLock()
    private let outcome: ResetUserAuthOutcome
    private let log: EventLog?
    private var _callCount = 0
    private var _reasons: [String] = []

    init(outcome: ResetUserAuthOutcome, log: EventLog? = nil) {
        self.outcome = outcome
        self.log = log
    }

    var callCount: Int {
        lock.withLock { _callCount }
    }

    var reasons: [String] {
        lock.withLock { _reasons }
    }

    func authenticate(reason: String) async -> ResetUserAuthOutcome {
        lock.withLock {
            _callCount += 1
            _reasons.append(reason)
        }
        await log?.append("auth")
        return outcome
    }
}

private final class StubProcessRunner: ResetProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (ResetProcessInvocation) throws -> ResetProcessResult
    private let log: EventLog?
    private var _invocations: [ResetProcessInvocation] = []

    init(
        log: EventLog? = nil,
        handler: @escaping @Sendable (ResetProcessInvocation) throws -> ResetProcessResult = { _ in
            ResetProcessResult(exitCode: 0, stdout: "", stderr: "")
        }
    ) {
        self.log = log
        self.handler = handler
    }

    var invocations: [ResetProcessInvocation] {
        lock.withLock { _invocations }
    }

    func run(_ invocation: ResetProcessInvocation) async throws -> ResetProcessResult {
        lock.withLock {
            _invocations.append(invocation)
        }
        await log?.append("run")
        return try handler(invocation)
    }
}

@Suite("ResetRunner M100 (U-60 / AC-233 / AC-128)")
struct ResetRunnerTests {

    // MARK: - Authentication Gate (M100)

    @Test("listUsers refuses to run when authentication is cancelled")
    func listUsersRefusesOnCancel() async {
        let auth = StubAuthenticator(outcome: .cancelled)
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.authCancelled) {
            _ = try await runner.listUsers()
        }
        #expect(auth.callCount == 1)
        #expect(proc.invocations.isEmpty)
    }

    @Test("listUsers refuses to run when authentication fails")
    func listUsersRefusesOnFailure() async {
        let auth = StubAuthenticator(outcome: .failed(reason: "Touch ID unavailable"))
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.authFailed(reason: "Touch ID unavailable")) {
            _ = try await runner.listUsers()
        }
        #expect(auth.callCount == 1)
        #expect(proc.invocations.isEmpty)
    }

    @Test("resetPassword refuses to run when authentication is cancelled")
    func resetPasswordRefusesOnCancel() async {
        let auth = StubAuthenticator(outcome: .cancelled)
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.authCancelled) {
            _ = try await runner.resetPassword(
                username: "alice",
                newPassword: "correct-horse-battery",
                confirmPassword: "correct-horse-battery"
            )
        }
        #expect(auth.callCount == 1)
        #expect(proc.invocations.isEmpty)
    }

    @Test("resetPassword refuses to run when authentication fails")
    func resetPasswordRefusesOnFailure() async {
        let auth = StubAuthenticator(outcome: .failed(reason: "denied"))
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.authFailed(reason: "denied")) {
            _ = try await runner.resetPassword(
                username: "alice",
                newPassword: "correct-horse-battery",
                confirmPassword: "correct-horse-battery"
            )
        }
        #expect(auth.callCount == 1)
        #expect(proc.invocations.isEmpty)
    }

    @Test("disableTwoFactor refuses to run when authentication is cancelled")
    func disableTwoFactorRefusesOnCancel() async {
        let auth = StubAuthenticator(outcome: .cancelled)
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.authCancelled) {
            _ = try await runner.disableTwoFactor(username: "alice")
        }
        #expect(auth.callCount == 1)
        #expect(proc.invocations.isEmpty)
    }

    @Test("disableTwoFactor refuses to run when authentication fails")
    func disableTwoFactorRefusesOnFailure() async {
        let auth = StubAuthenticator(outcome: .failed(reason: "locked"))
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.authFailed(reason: "locked")) {
            _ = try await runner.disableTwoFactor(username: "alice")
        }
        #expect(auth.callCount == 1)
        #expect(proc.invocations.isEmpty)
    }

    @Test("authentication strictly precedes process execution for every command")
    func authPrecedesProcessExecution() async throws {
        let log = EventLog()
        let auth = StubAuthenticator(outcome: .authenticated, log: log)
        let proc = StubProcessRunner(log: log) { _ in
            ResetProcessResult(exitCode: 0, stdout: "ok\n", stderr: "")
        }
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        _ = try await runner.listUsers(reason: "List accounts")
        _ = try await runner.resetPassword(
            username: "alice",
            newPassword: "new-password-1234",
            confirmPassword: "new-password-1234",
            reason: "Reset password"
        )
        _ = try await runner.disableTwoFactor(username: "alice", reason: "Disable 2FA")

        let events = await log.events
        #expect(events == ["auth", "run", "auth", "run", "auth", "run"])
        #expect(auth.reasons == ["List accounts", "Reset password", "Disable 2FA"])
    }

    // MARK: - Canonical argv & stdin split (AC-128 / AC-233)

    @Test("listUsers builds exact canonical launch.py argv with nil stdin")
    func listUsersArgv() async throws {
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner { _ in
            ResetProcessResult(
                exitCode: 0,
                stdout: "alice                            admin     2fa \nbob                              viewer        \n",
                stderr: ""
            )
        }
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        let users = try await runner.listUsers()
        #expect(proc.invocations.count == 1)
        let inv = proc.invocations[0]
        #expect(inv.executablePath == testConfig.pythonPath)
        #expect(inv.arguments == [
            "-I", "-B",
            testConfig.launchPyPath,
            "script",
            "app/auth.py",
            "list-users",
        ])
        #expect(inv.stdin == nil)
        #expect(inv.environment == ["SENTINEL_DATA": testConfig.dataDirectoryPath])
        #expect(inv.timeoutSeconds == testConfig.timeoutSeconds)
        #expect(users == [
            ResetAccount(username: "alice", role: "admin", hasTwoFactor: true, isDisabled: false),
            ResetAccount(username: "bob", role: "viewer", hasTwoFactor: false, isDisabled: false),
        ])
    }

    @Test("resetPassword builds exact argv with password strictly on stdin plus single newline")
    func resetPasswordArgvAndStdinSplit() async throws {
        let secret = "Sup3r!S3cret#Pass-9876"
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner { _ in
            ResetProcessResult(exitCode: 0, stdout: "Password changed for alice.\n", stderr: "")
        }
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        let message = try await runner.resetPassword(
            username: "alice",
            newPassword: secret,
            confirmPassword: secret
        )
        #expect(message.contains("alice"))
        #expect(proc.invocations.count == 1)
        let inv = proc.invocations[0]
        #expect(inv.executablePath == testConfig.pythonPath)
        #expect(inv.arguments == [
            "-I", "-B",
            testConfig.launchPyPath,
            "script",
            "app/auth.py",
            "reset-password",
            "alice",
        ])
        #expect(inv.stdin == secret + "\n")
        #expect(inv.environment == ["SENTINEL_DATA": testConfig.dataDirectoryPath])
        #expect(!inv.executablePath.contains(secret))
        #expect(!inv.arguments.contains(where: { $0.contains(secret) }))
        #expect(!inv.environment.contains(where: { $0.key.contains(secret) || $0.value.contains(secret) }))
        #expect(!inv.environment.keys.contains(where: { $0.hasPrefix("PYTHON") }))
    }

    @Test("disableTwoFactor builds exact canonical launch.py argv with nil stdin")
    func disableTwoFactorArgv() async throws {
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner { _ in
            ResetProcessResult(exitCode: 0, stdout: "Two-factor authentication is off for alice.\n", stderr: "")
        }
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        let message = try await runner.disableTwoFactor(username: "alice")
        #expect(message.contains("alice"))
        #expect(proc.invocations.count == 1)
        let inv = proc.invocations[0]
        #expect(inv.executablePath == testConfig.pythonPath)
        #expect(inv.arguments == [
            "-I", "-B",
            testConfig.launchPyPath,
            "script",
            "app/auth.py",
            "disable-2fa",
            "alice",
        ])
        #expect(inv.stdin == nil)
        #expect(inv.environment == ["SENTINEL_DATA": testConfig.dataDirectoryPath])
    }

    // MARK: - Subcommand & Username Validation

    @Test("ResetCommand maps exact CLI subcommand strings")
    func resetCommandSubcommands() {
        #expect(ResetCommand.listUsers.subcommand == "list-users")
        #expect(ResetCommand.listUsers.username == nil)
        #expect(ResetCommand.resetPassword(username: "alice").subcommand == "reset-password")
        #expect(ResetCommand.resetPassword(username: "alice").username == "alice")
        #expect(ResetCommand.disableTwoFactor(username: "alice").subcommand == "disable-2fa")
        #expect(ResetCommand.disableTwoFactor(username: "alice").username == "alice")
    }

    @Test("validateUsername accepts valid usernames", arguments: [
        "admin",
        "alice_1",
        "bob.smith",
        "user-2",
        "ops@local",
    ])
    func validUsernamesAccepted(username: String) throws {
        #expect(try ResetRunner.validateUsername(username) == username)
    }

    @Test("validateUsername rejects unsafe usernames", arguments: [
        "",
        "-",
        "-admin",
        "--help",
        "alice bob",
        " alice",
        "alice ",
        "alice\t",
        "alice\n",
        "alice\r",
        "alice\0bob",
    ])
    func invalidUsernamesRejected(username: String) {
        #expect(throws: ResetRunnerError.invalidUsername) {
            _ = try ResetRunner.validateUsername(username)
        }
    }

    @Test("invalid username prevents process execution on resetPassword and disableTwoFactor")
    func invalidUsernameBlocksExecution() async {
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.invalidUsername) {
            _ = try await runner.resetPassword(
                username: "--help",
                newPassword: "valid-password-123",
                confirmPassword: "valid-password-123"
            )
        }
        await #expect(throws: ResetRunnerError.invalidUsername) {
            _ = try await runner.disableTwoFactor(username: "bad user")
        }
        #expect(proc.invocations.isEmpty)
    }

    // MARK: - Password Validation

    @Test("password shorter than 10 chars rejected locally without spawning")
    func shortPasswordRejected() async {
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.passwordTooShort(minimum: 10)) {
            _ = try await runner.resetPassword(
                username: "alice",
                newPassword: "ninechars",
                confirmPassword: "ninechars"
            )
        }
        #expect(proc.invocations.isEmpty)
    }

    @Test("password of exactly 10 chars accepted")
    func exactMinimumPasswordAccepted() throws {
        let valid = try ResetRunner.validatePassword("0123456789", confirm: "0123456789")
        #expect(valid == "0123456789")
    }

    @Test("password containing newline, carriage return, or NUL rejected locally", arguments: [
        "valid-pass\nword",
        "valid-pass\rword",
        "valid-pass\0word",
    ])
    func controlCharsInPasswordRejected(badPassword: String) async {
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.passwordContainsNewline) {
            _ = try await runner.resetPassword(
                username: "alice",
                newPassword: badPassword,
                confirmPassword: badPassword
            )
        }
        #expect(proc.invocations.isEmpty)
    }

    @Test("mismatched password confirmation rejected locally without spawning")
    func mismatchedPasswordRejected() async {
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.passwordMismatch) {
            _ = try await runner.resetPassword(
                username: "alice",
                newPassword: "first-password-123",
                confirmPassword: "other-password-123"
            )
        }
        #expect(proc.invocations.isEmpty)
    }

    // MARK: - Error / Timeout / Non-zero Exit Mapping

    @Test("timed out process maps to ResetRunnerError.timedOut")
    func timeoutMapped() async {
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner { _ in
            ResetProcessResult(exitCode: -1, stdout: "", stderr: "killed", timedOut: true)
        }
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        await #expect(throws: ResetRunnerError.timedOut) {
            _ = try await runner.listUsers()
        }
    }

    @Test("non-zero exit maps to commandFailed")
    func nonZeroExitMapped() async {
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner { _ in
            ResetProcessResult(exitCode: 1, stdout: "", stderr: "No user named 'ghost'\n")
        }
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        do {
            _ = try await runner.disableTwoFactor(username: "ghost")
            Issue.record("Expected commandFailed")
        } catch let error as ResetRunnerError {
            if case let .commandFailed(exitCode, message) = error {
                #expect(exitCode == 1)
                #expect(message.contains("No user named 'ghost'"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("thrown runner error maps to launchFailed")
    func runnerThrowMapped() async {
        struct Boom: Error, CustomStringConvertible {
            let description = "spawn failed"
        }
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner { _ in
            throw Boom()
        }
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        do {
            _ = try await runner.listUsers()
            Issue.record("Expected launchFailed")
        } catch let error as ResetRunnerError {
            if case let .launchFailed(message) = error {
                #expect(message.contains("spawn failed"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    // MARK: - Zero Secret Leakage

    @Test("ResetProcessInvocation redacts stdin in description, debugDescription, and Mirror")
    func invocationRedactsPassword() throws {
        let secret = "UltraSecret!Password42"
        let auth = StubAuthenticator(outcome: .authenticated)
        let proc = StubProcessRunner()
        let runner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: proc)

        let inv = try runner.makeInvocation(command: .resetPassword(username: "alice"), password: secret)
        #expect(!inv.description.contains(secret))
        #expect(!inv.debugDescription.contains(secret))
        let mirrored = String(describing: Mirror(reflecting: inv).children.map { "\($0.label ?? ""):\($0.value)" })
        #expect(!mirrored.contains(secret))
    }

    @Test("resetPassword scrubs echoed secret from stderr and thrown errors")
    func echoedSecretScrubbedFromErrors() async {
        let secret = "DoNotLeakThis!Password99"
        let auth = StubAuthenticator(outcome: .authenticated)

        let stderrProc = StubProcessRunner { _ in
            ResetProcessResult(exitCode: 1, stdout: "", stderr: "bad input: \(secret)\n")
        }
        let stderrRunner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: stderrProc)
        do {
            _ = try await stderrRunner.resetPassword(
                username: "alice",
                newPassword: secret,
                confirmPassword: secret
            )
            Issue.record("Expected commandFailed")
        } catch let error as ResetRunnerError {
            #expect(!error.description.contains(secret))
            #expect(!error.debugDescription.contains(secret))
        }

        struct SecretBoom: Error, CustomStringConvertible {
            let description: String
        }
        let throwProc = StubProcessRunner { _ in
            throw SecretBoom(description: "boom \(secret)")
        }
        let throwRunner = ResetRunner(configuration: testConfig, authenticator: auth, processRunner: throwProc)
        do {
            _ = try await throwRunner.resetPassword(
                username: "alice",
                newPassword: secret,
                confirmPassword: secret
            )
            Issue.record("Expected launchFailed")
        } catch let error as ResetRunnerError {
            #expect(!error.description.contains(secret))
            #expect(!error.debugDescription.contains(secret))
        }
    }

    // MARK: - parseUsers

    @Test("parseUsers parses auth.py list-users rows and ignores banner/blank lines")
    func parseUsersOutput() {
        let sample = """
        alice                            admin     2fa 
        bob                              viewer        disabled
        charlie                          operator      

        (sign-in is off: no accounts)
        """
        let accounts = ResetRunner.parseUsers(sample)
        #expect(accounts == [
            ResetAccount(username: "alice", role: "admin", hasTwoFactor: true, isDisabled: false),
            ResetAccount(username: "bob", role: "viewer", hasTwoFactor: false, isDisabled: true),
            ResetAccount(username: "charlie", role: "operator", hasTwoFactor: false, isDisabled: false),
        ])
        #expect(ResetRunner.parseUsers("").isEmpty)
        #expect(ResetRunner.parseUsers("(sign-in is off: no accounts)\n").isEmpty)
    }
}
