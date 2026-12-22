// Reset sign-in runner via canonical launch.py bootstrap and app/auth.py CLI (U-60, AC-233, AC-128).
// Enforces macOS user authentication before spawning any process, keeps passwords strictly on stdin,
// runs Python with -I -B and a minimal SENTINEL_DATA-only environment, and redacts secrets everywhere.

import Foundation

public enum ResetCommand: Equatable, Sendable {
    case listUsers
    case resetPassword(username: String)
    case disableTwoFactor(username: String)

    public var subcommand: String {
        switch self {
        case .listUsers:
            return "list-users"
        case .resetPassword:
            return "reset-password"
        case .disableTwoFactor:
            return "disable-2fa"
        }
    }

    public var username: String? {
        switch self {
        case .listUsers:
            return nil
        case let .resetPassword(username), let .disableTwoFactor(username):
            return username
        }
    }
}

public enum ResetUserAuthOutcome: Equatable, Sendable {
    case authenticated
    case cancelled
    case failed(reason: String)
}

public protocol ResetUserAuthenticating: Sendable {
    func authenticate(reason: String) async -> ResetUserAuthOutcome
}

public struct ResetProcessInvocation: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable
{
    public let executablePath: String
    public let arguments: [String]
    public let environment: [String: String]
    public let stdin: String?
    public let timeoutSeconds: Double

    public init(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        stdin: String?,
        timeoutSeconds: Double
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.stdin = stdin
        self.timeoutSeconds = timeoutSeconds
    }

    private var redactedStdinSummary: String {
        stdin == nil ? "nil" : "<redacted>"
    }

    public var description: String {
        "ResetProcessInvocation(executablePath: \(executablePath), arguments: \(arguments), environment: \(environment), stdin: \(redactedStdinSummary), timeoutSeconds: \(timeoutSeconds))"
    }

    public var debugDescription: String {
        description
    }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "executablePath": executablePath,
                "arguments": arguments,
                "environment": environment,
                "stdin": redactedStdinSummary,
                "timeoutSeconds": timeoutSeconds,
            ],
            displayStyle: .struct
        )
    }
}

public struct ResetProcessResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

public protocol ResetProcessRunning: Sendable {
    func run(_ invocation: ResetProcessInvocation) async throws -> ResetProcessResult
}

public struct ResetAccount: Equatable, Sendable {
    public let username: String
    public let role: String
    public let hasTwoFactor: Bool
    public let isDisabled: Bool

    public init(username: String, role: String, hasTwoFactor: Bool, isDisabled: Bool) {
        self.username = username
        self.role = role
        self.hasTwoFactor = hasTwoFactor
        self.isDisabled = isDisabled
    }
}

public enum ResetRunnerError: Error, Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case authCancelled
    case authFailed(reason: String)
    case invalidUsername
    case passwordTooShort(minimum: Int)
    case passwordContainsNewline
    case passwordMismatch
    case timedOut
    case commandFailed(exitCode: Int32, message: String)
    case launchFailed(message: String)

    public var description: String {
        switch self {
        case .authCancelled:
            return "Authentication was cancelled."
        case let .authFailed(reason):
            return "Authentication failed: \(reason)"
        case .invalidUsername:
            return "Username is invalid."
        case let .passwordTooShort(minimum):
            return "Password must be at least \(minimum) characters."
        case .passwordContainsNewline:
            return "Password cannot contain newlines or null characters."
        case .passwordMismatch:
            return "Passwords do not match."
        case .timedOut:
            return "The reset command timed out."
        case let .commandFailed(exitCode, message):
            return "Command failed (exit \(exitCode)): \(message)"
        case let .launchFailed(message):
            return "Failed to run reset command: \(message)"
        }
    }

    public var debugDescription: String {
        description
    }
}

public struct ResetRunnerConfiguration: Equatable, Sendable {
    public static let defaultTimeoutSeconds: Double = 30.0
    public static let minimumPasswordLength: Int = 10
    public static let authScriptRelativePath: String = "app/auth.py"

    public let pythonPath: String
    public let launchPyPath: String
    public let dataDirectoryPath: String
    public let timeoutSeconds: Double

    public init(
        pythonPath: String,
        launchPyPath: String,
        dataDirectoryPath: String,
        timeoutSeconds: Double = Self.defaultTimeoutSeconds
    ) {
        self.pythonPath = pythonPath
        self.launchPyPath = launchPyPath
        self.dataDirectoryPath = dataDirectoryPath
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct ResetRunner: Sendable {
    public let configuration: ResetRunnerConfiguration
    public let authenticator: any ResetUserAuthenticating
    public let processRunner: any ResetProcessRunning

    public init(
        configuration: ResetRunnerConfiguration,
        authenticator: any ResetUserAuthenticating,
        processRunner: any ResetProcessRunning
    ) {
        self.configuration = configuration
        self.authenticator = authenticator
        self.processRunner = processRunner
    }

    public static func validateUsername(_ username: String) throws(ResetRunnerError) -> String {
        guard !username.isEmpty else {
            throw .invalidUsername
        }
        guard !username.hasPrefix("-") else {
            throw .invalidUsername
        }
        for scalar in username.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.value == 0 || CharacterSet.controlCharacters.contains(scalar) {
                throw .invalidUsername
            }
        }
        return username
    }

    public static func validatePassword(_ password: String, confirm: String) throws(ResetRunnerError) -> String {
        if password.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) {
            throw .passwordContainsNewline
        }
        if password.count < ResetRunnerConfiguration.minimumPasswordLength {
            throw .passwordTooShort(minimum: ResetRunnerConfiguration.minimumPasswordLength)
        }
        if password != confirm {
            throw .passwordMismatch
        }
        return password
    }

    public func makeInvocation(command: ResetCommand, password: String? = nil) throws(ResetRunnerError) -> ResetProcessInvocation {
        var arguments = [
            "-I", "-B",
            configuration.launchPyPath,
            "script",
            ResetRunnerConfiguration.authScriptRelativePath,
            command.subcommand,
        ]
        if let rawUsername = command.username {
            let username = try Self.validateUsername(rawUsername)
            arguments.append(username)
        }

        let stdinValue: String?
        if case .resetPassword = command {
            guard let password else {
                throw .passwordTooShort(minimum: ResetRunnerConfiguration.minimumPasswordLength)
            }
            let validated = try Self.validatePassword(password, confirm: password)
            stdinValue = validated + "\n"
        } else {
            stdinValue = nil
        }

        return ResetProcessInvocation(
            executablePath: configuration.pythonPath,
            arguments: arguments,
            environment: ["SENTINEL_DATA": configuration.dataDirectoryPath],
            stdin: stdinValue,
            timeoutSeconds: configuration.timeoutSeconds
        )
    }

    public static func parseUsers(_ stdout: String) -> [ResetAccount] {
        var accounts: [ResetAccount] = []
        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("(") {
                continue
            }
            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard tokens.count >= 2 else {
                continue
            }
            let username = tokens[0]
            let role = tokens[1]
            let flags = Set(tokens.dropFirst(2).map { $0.lowercased() })
            accounts.append(
                ResetAccount(
                    username: username,
                    role: role,
                    hasTwoFactor: flags.contains("2fa"),
                    isDisabled: flags.contains("disabled")
                )
            )
        }
        return accounts
    }

    public func listUsers(
        reason: String = "Authenticate to reset Sentinel Eye sign-in"
    ) async throws(ResetRunnerError) -> [ResetAccount] {
        try await requireAuthentication(reason: reason)
        let invocation = try makeInvocation(command: .listUsers)
        let result = try await execute(invocation, secret: nil)
        return Self.parseUsers(result.stdout)
    }

    public func resetPassword(
        username: String,
        newPassword: String,
        confirmPassword: String,
        reason: String = "Authenticate to reset Sentinel Eye sign-in"
    ) async throws(ResetRunnerError) -> String {
        try await requireAuthentication(reason: reason)
        let validatedPassword = try Self.validatePassword(newPassword, confirm: confirmPassword)
        let invocation = try makeInvocation(command: .resetPassword(username: username), password: validatedPassword)
        let result = try await execute(invocation, secret: validatedPassword)
        return Self.scrub(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), secret: validatedPassword)
    }

    public func disableTwoFactor(
        username: String,
        reason: String = "Authenticate to reset Sentinel Eye sign-in"
    ) async throws(ResetRunnerError) -> String {
        try await requireAuthentication(reason: reason)
        let invocation = try makeInvocation(command: .disableTwoFactor(username: username))
        let result = try await execute(invocation, secret: nil)
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func requireAuthentication(reason: String) async throws(ResetRunnerError) {
        switch await authenticator.authenticate(reason: reason) {
        case .authenticated:
            return
        case .cancelled:
            throw .authCancelled
        case let .failed(reason):
            throw .authFailed(reason: reason)
        }
    }

    private func execute(
        _ invocation: ResetProcessInvocation,
        secret: String?
    ) async throws(ResetRunnerError) -> ResetProcessResult {
        let result: ResetProcessResult
        do {
            result = try await processRunner.run(invocation)
        } catch {
            let safeMessage = Self.scrub(String(describing: error), secret: secret)
            throw .launchFailed(message: safeMessage)
        }

        if result.timedOut {
            throw .timedOut
        }

        if result.exitCode != 0 {
            let raw = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = Self.scrub(raw.isEmpty ? fallback : raw, secret: secret)
            throw .commandFailed(exitCode: result.exitCode, message: message)
        }

        return result
    }

    private static func scrub(_ text: String, secret: String?) -> String {
        guard let secret, !secret.isEmpty else {
            return text
        }
        return text.replacingOccurrences(of: secret, with: "<redacted>")
    }
}
