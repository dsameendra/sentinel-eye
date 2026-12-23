// U-27 / AC-202..AC-205 / AC-217 / AC-234 / F-020 / F-021 / F-026 / L-016 / M-008 / M-011:
// Fail-first tests for session launch decisions, sign-in & 2FA state transitions,
// rate-limit countdowns, 401/4401 invalidation, Set-Cookie refresh, token redaction,
// and fail-closed Keychain SessionStoreCore behavior (including 2 s read deadline).
//
// Exact public Swift API contract expected in SentinelCore (mac/SentinelCore/Sources/SentinelCore/API/SessionDecision.swift):
//
//   public enum SessionConstants {
//       public static let keychainService: String                  // "com.sentineleye.session"
//       public static let keychainAccount: String                  // "session"
//       public static let sessionCookieName: String                // "se_session"
//       public static let keychainReadTimeoutSeconds: Double       // 2.0
//   }
//
//   public enum KeychainError: Error, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
//       case itemNotFound
//       case timedOut
//       case locked
//       case accessDenied
//       case corruptData
//       case osStatus(Int32)
//   }
//
//   public struct KeychainPolicy: Equatable, Sendable {
//       public let service: String
//       public let account: String
//       public let useDataProtectionKeychain: Bool
//       public let requiresDesignatedRequirementACL: Bool
//       public let readTimeoutSeconds: Double
//       public init(
//           service: String = SessionConstants.keychainService,
//           account: String = SessionConstants.keychainAccount,
//           useDataProtectionKeychain: Bool = false,
//           requiresDesignatedRequirementACL: Bool = true,
//           readTimeoutSeconds: Double = SessionConstants.keychainReadTimeoutSeconds
//       )
//       /// Fail-closed default per AC-234: legacy file-based keychain with DR-bound ACL, no data-protection flag.
//       public static let failClosedDefault: KeychainPolicy
//   }
//
//   public protocol KeychainStoring: Sendable {
//       func read(service: String, account: String) async throws -> String?
//       func write(_ value: String, service: String, account: String) async throws
//       func delete(service: String, account: String) async throws
//   }
//
//   public struct SessionToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
//       public let rawValue: String
//       public init?(rawValue: String)
//       // description/debugDescription/customMirror always redact rawValue
//   }
//
//   public enum SetCookieParser {
//       public static func extractSessionToken(
//           from headers: [String: String],
//           cookieName: String = SessionConstants.sessionCookieName
//       ) -> SessionToken?
//       public static func extractSessionToken(
//           fromSetCookieLines lines: [String],
//           cookieName: String = SessionConstants.sessionCookieName
//       ) -> SessionToken?
//   }
//
//   public enum LaunchOutcome: Equatable, Sendable {
//       case shellSignInOff(MeDTO)
//       case shellAuthenticated(MeDTO)
//       case forceTwoFactor(MeDTO?)
//       case signIn(clearStoredSession: Bool, message: String?)
//       case backendRejectedApp
//       case serverUnreachable(message: String)
//   }
//
//   public enum LaunchInputError: Equatable, Sendable {
//       case api(APIError)
//       case network(String)
//       case timedOut
//   }
//
//   public struct InvalidationAction: Equatable, Sendable {
//       public let closeAllSockets: Bool
//       public let deleteStoredSession: Bool
//       public let transitionToSignIn: Bool
//       public let savedRoute: String?
//       public init(
//           closeAllSockets: Bool,
//           deleteStoredSession: Bool,
//           transitionToSignIn: Bool,
//           savedRoute: String?
//       )
//   }
//
//   public enum AuthStep: Equatable, Sendable {
//       case credentials
//       case twoFactor(useRecoveryCode: Bool)
//       case authenticated
//       case signInOff
//   }
//
//   public struct LoginRequestBody: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
//       public let username: String
//       public let password: String
//       public let remember: Bool   // always true (AC-203 / L-016)
//       public init(username: String, password: String)
//   }
//
//   public enum SignInFocusField: Equatable, Sendable {
//       case username
//       case password
//       case twoFactorCode
//   }
//
//   public struct RateLimitCountdown: Equatable, Sendable {
//       public let retryAfterSeconds: Int
//       public let expiresAt: Double
//       public init?(retryAfter: Int?, now: Double)
//       public func remainingSeconds(at now: Double) -> Int
//       public func isExpired(at now: Double) -> Bool
//       public func message(at now: Double) -> String
//   }
//
//   public struct SignInState: Equatable, Sendable {
//       public var step: AuthStep
//       public var errorMessage: String?
//       public var focusField: SignInFocusField?
//       public var selectPassword: Bool
//       public var rateLimit: RateLimitCountdown?
//       public init(
//           step: AuthStep = .credentials,
//           errorMessage: String? = nil,
//           focusField: SignInFocusField? = nil,
//           selectPassword: Bool = false,
//           rateLimit: RateLimitCountdown? = nil
//       )
//       public func isSubmitDisabled(at now: Double) -> Bool
//       public mutating func tick(at now: Double)
//   }
//
//   public enum SessionDecision {
//       public static func launch(me: MeDTO, hadStoredSession: Bool) -> LaunchOutcome
//       public static func launch(error: LaunchInputError, hadStoredSession: Bool) -> LaunchOutcome
//       public static func shouldInvalidateSession(httpError: APIError) -> Bool
//       public static func shouldInvalidateSession(webSocketCloseCode: Int) -> Bool
//       public static func handleInvalidation(
//           currentlySignedIn: Bool,
//           currentRoute: String?,
//           previousSavedRoute: String?
//       ) -> InvalidationAction
//       public static func validateCredentials(username: String, password: String) -> String?
//       public static func isValidTwoFactorCode(_ input: String, recovery: Bool) -> Bool
//       public static func applyLoginError(_ error: APIError, now: Double) -> SignInState
//       public static func applyTwoFactorError(_ error: APIError, useRecoveryCode: Bool, now: Double) -> SignInState
//   }
//
//   public struct SessionLoadResult: Equatable, Sendable {
//       public let token: SessionToken?
//       public let warning: String?
//       public let error: KeychainError?
//       public init(token: SessionToken?, warning: String? = nil, error: KeychainError? = nil)
//   }
//
//   public actor SessionStoreCore {
//       public let policy: KeychainPolicy
//       public private(set) var currentToken: SessionToken?
//       public private(set) var lastWarning: String?
//       public private(set) var savedRoute: String?
//       public var isSignedIn: Bool { get }
//       public init(keychain: any KeychainStoring, policy: KeychainPolicy = .failClosedDefault)
//       public func loadStoredSession() async -> SessionLoadResult
//       public func saveSession(_ token: SessionToken) async -> String?
//       public func applySetCookie(from headers: [String: String]) async -> Bool
//       public func clearSession() async
//       public func signOut(
//           logout: @Sendable () async throws -> Void,
//           closeAllSockets: @Sendable () async -> Void
//       ) async
//       public func handleUnauthorized(
//           currentRoute: String? = nil,
//           closeAllSockets: @Sendable () async -> Void
//       ) async -> Bool
//       public func consumeSavedRoute() -> String?
//   }

import Foundation
import Testing
@testable import SentinelCore

// MARK: - Fake Keychain

private actor FakeKeychain: KeychainStoring {
    var items: [String: String] = [:]
    var readError: KeychainError?
    var writeError: KeychainError?
    var deleteError: KeychainError?
    var readDelayNanoseconds: UInt64 = 0
    var readCalls: [(service: String, account: String)] = []
    var writeCalls: [(service: String, account: String, value: String)] = []
    var deleteCalls: [(service: String, account: String)] = []

    private func key(service: String, account: String) -> String {
        "\(service)::\(account)"
    }

    func seed(value: String, service: String = SessionConstants.keychainService, account: String = SessionConstants.keychainAccount) {
        items[key(service: service, account: account)] = value
    }

    func setReadError(_ error: KeychainError?) { readError = error }
    func setWriteError(_ error: KeychainError?) { writeError = error }
    func setDeleteError(_ error: KeychainError?) { deleteError = error }
    func setReadDelay(_ nanoseconds: UInt64) { readDelayNanoseconds = nanoseconds }

    func read(service: String, account: String) async throws -> String? {
        readCalls.append((service, account))
        if readDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: readDelayNanoseconds)
        }
        if let readError {
            throw readError
        }
        return items[key(service: service, account: account)]
    }

    func write(_ value: String, service: String, account: String) async throws {
        writeCalls.append((service, account, value))
        if let writeError {
            throw writeError
        }
        items[key(service: service, account: account)] = value
    }

    func delete(service: String, account: String) async throws {
        deleteCalls.append((service, account))
        if let deleteError {
            throw deleteError
        }
        items.removeValue(forKey: key(service: service, account: account))
    }

    func storedValue(service: String = SessionConstants.keychainService, account: String = SessionConstants.keychainAccount) -> String? {
        items[key(service: service, account: account)]
    }
}

private actor EventLog {
    var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

private func makeMe(
    authEnabled: Bool,
    via: String,
    role: String? = nil,
    limited: Bool = false,
    sessionId: String? = nil,
    user: MeUserDTO? = nil
) -> MeDTO {
    MeDTO(
        authEnabled: authEnabled,
        via: via,
        role: role,
        limited: limited,
        sessionId: sessionId,
        user: user
    )
}

// MARK: - Launch decision tree (AC-202, AC-206)

@Suite("Session launch decision tree (AC-202, AC-206)")
struct SessionLaunchDecisionTests {
    @Test("auth disabled via none opens shell with sign-in off state")
    func authDisabledViaNone() {
        let me = makeMe(authEnabled: false, via: "none", role: "admin")
        #expect(SessionDecision.launch(me: me, hadStoredSession: false) == .shellSignInOff(me))
        #expect(SessionDecision.launch(me: me, hadStoredSession: true) == .shellSignInOff(me))
    }

    @Test("auth disabled via anon rejects backend and never assumes admin")
    func authDisabledViaAnon() {
        let me = makeMe(authEnabled: false, via: "anon", role: nil)
        #expect(SessionDecision.launch(me: me, hadStoredSession: false) == .backendRejectedApp)
        #expect(SessionDecision.launch(me: me, hadStoredSession: true) == .backendRejectedApp)
    }

    @Test("auth disabled with unexpected via fails closed to backendRejectedApp")
    func authDisabledUnknownVia() {
        let me = makeMe(authEnabled: false, via: "unexpected", role: "admin")
        #expect(SessionDecision.launch(me: me, hadStoredSession: false) == .backendRejectedApp)
    }

    @Test("auth enabled via session opens authenticated shell")
    func authEnabledViaSession() {
        let user = MeUserDTO(id: 1, username: "sam", kind: "person", role: "operator", hasTotp: true)
        let me = makeMe(authEnabled: true, via: "session", role: "operator", limited: false, sessionId: "s1", user: user)
        #expect(SessionDecision.launch(me: me, hadStoredSession: true) == .shellAuthenticated(me))
    }

    @Test("auth enabled via bypass opens authenticated shell")
    func authEnabledViaBypass() {
        let me = makeMe(authEnabled: true, via: "bypass", role: "viewer", limited: false)
        #expect(SessionDecision.launch(me: me, hadStoredSession: false) == .shellAuthenticated(me))
    }

    @Test("auth enabled via anon routes to sign-in and clears stored cookie if present")
    func authEnabledViaAnon() {
        let me = makeMe(authEnabled: true, via: "anon", role: nil)
        #expect(SessionDecision.launch(me: me, hadStoredSession: true) == .signIn(clearStoredSession: true, message: nil))
        #expect(SessionDecision.launch(me: me, hadStoredSession: false) == .signIn(clearStoredSession: false, message: nil))
    }

    @Test("auth enabled with unknown via fails closed to sign-in")
    func authEnabledUnknownVia() {
        let me = makeMe(authEnabled: true, via: "unknown", role: "admin")
        #expect(SessionDecision.launch(me: me, hadStoredSession: true) == .signIn(clearStoredSession: true, message: nil))
    }

    @Test("auth enabled with limited true forces 2FA enrolment")
    func forcedTwoFactorFlag() {
        let me = makeMe(authEnabled: true, via: "session", role: "admin", limited: true)
        #expect(SessionDecision.launch(me: me, hadStoredSession: true) == .forceTwoFactor(me))
    }

    @Test("auth enabled via anon with limited true still routes to sign-in first")
    func anonWithLimitedStillSignsIn() {
        let me = makeMe(authEnabled: true, via: "anon", role: nil, limited: true)
        #expect(SessionDecision.launch(me: me, hadStoredSession: true) == .signIn(clearStoredSession: true, message: nil))
    }

    @Test("launch errors map fail-closed and never assume admin")
    func launchErrors() {
        #expect(
            SessionDecision.launch(error: .api(.unauthorized(code: "auth_required", detail: "Sign in")), hadStoredSession: true)
                == .signIn(clearStoredSession: true, message: nil)
        )
        #expect(
            SessionDecision.launch(error: .api(.unauthorized(code: "auth_required", detail: "Sign in")), hadStoredSession: false)
                == .signIn(clearStoredSession: false, message: nil)
        )
        #expect(
            SessionDecision.launch(error: .api(.forbidden(code: "2fa_required", detail: "Enrol 2FA")), hadStoredSession: true)
                == .forceTwoFactor(nil)
        )
        #expect(
            SessionDecision.launch(error: .api(.forbidden(code: "forbidden", detail: "Denied")), hadStoredSession: true)
                == .serverUnreachable(message: "Denied")
        )
        #expect(
            SessionDecision.launch(error: .api(.serverError(status: 500, detail: "boom")), hadStoredSession: true)
                == .serverUnreachable(message: "boom")
        )
        #expect(
            SessionDecision.launch(error: .api(.decodingError("bad json")), hadStoredSession: true)
                == .serverUnreachable(message: "bad json")
        )
        #expect(
            SessionDecision.launch(error: .network("connection refused"), hadStoredSession: true)
                == .serverUnreachable(message: "connection refused")
        )
        if case .serverUnreachable(let message) = SessionDecision.launch(error: .timedOut, hadStoredSession: true) {
            #expect(!message.isEmpty)
        } else {
            Issue.record("expected .serverUnreachable for .timedOut")
        }
    }
}

// MARK: - Sign-in & 2FA state transitions (AC-203, AC-204, F-020, F-021, F-026)

@Suite("Sign-in, 2FA, and rate-limit countdown (AC-203, AC-204)")
struct SessionSignInTests {
    @Test("LoginRequestBody always forces remember true")
    func loginBodyForcesRememberTrue() throws {
        let body = LoginRequestBody(username: "alice", password: "secret-password-123")
        #expect(body.remember == true)
        #expect(!String(describing: body).contains("secret-password-123"))
        #expect(!String(reflecting: body).contains("secret-password-123"))

        let data = try JSONEncoder().encode(body)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["username"] as? String == "alice")
        #expect(json?["password"] as? String == "secret-password-123")
        #expect(json?["remember"] as? Bool == true)
    }

    @Test("empty username or password rejects locally with exact message")
    func emptyCredentialsValidation() {
        let expected = "Enter your username and password."
        #expect(SessionDecision.validateCredentials(username: "", password: "pw") == expected)
        #expect(SessionDecision.validateCredentials(username: "   ", password: "pw") == expected)
        #expect(SessionDecision.validateCredentials(username: "alice", password: "") == expected)
        #expect(SessionDecision.validateCredentials(username: "alice", password: "pw") == nil)
    }

    @Test("login 401 selects password field with wrong-credentials message")
    func loginUnauthorized() {
        let state = SessionDecision.applyLoginError(
            .unauthorized(code: "auth_required", detail: "bad"),
            now: 100
        )
        #expect(state.step == .credentials)
        #expect(state.errorMessage == "Wrong username or password")
        #expect(state.focusField == .password)
        #expect(state.selectPassword == true)
        #expect(state.rateLimit == nil)
    }

    @Test("login 409 returns to sign-in-off shell state")
    func loginConflictSignInOff() {
        let state = SessionDecision.applyLoginError(
            .httpError(status: 409, code: nil, detail: "Sign-in is off"),
            now: 100
        )
        #expect(state.step == .signInOff)
        #expect(state.errorMessage == "Sign-in is off")
    }

    @Test("login 429 starts countdown, disables submit until 0, and clears on expiry")
    func loginRateLimitCountdown() {
        var state = SessionDecision.applyLoginError(
            .rateLimited(retryAfter: 5, detail: "slow down"),
            now: 100.0
        )
        #expect(state.step == .credentials)
        #expect(state.rateLimit?.retryAfterSeconds == 5)
        #expect(state.isSubmitDisabled(at: 100.0) == true)
        #expect(state.rateLimit?.remainingSeconds(at: 100.0) == 5)
        #expect(state.errorMessage == "Too many attempts; try again in 5 s")

        // Mid-tick rounds up remaining seconds
        state.tick(at: 102.2)
        #expect(state.isSubmitDisabled(at: 102.2) == true)
        #expect(state.rateLimit?.remainingSeconds(at: 102.2) == 3)
        #expect(state.errorMessage == "Too many attempts; try again in 3 s")

        // Exact expiry boundary enables submit and clears rate-limit state
        state.tick(at: 105.0)
        #expect(state.isSubmitDisabled(at: 105.0) == false)
        #expect(state.rateLimit == nil)
        #expect(state.errorMessage == nil)
    }

    @Test("rate limit countdown returns nil for nil or non-positive Retry-After")
    func rateLimitNilAndZero() {
        #expect(RateLimitCountdown(retryAfter: nil, now: 10) == nil)
        #expect(RateLimitCountdown(retryAfter: 0, now: 10) == nil)
        #expect(RateLimitCountdown(retryAfter: -3, now: 10) == nil)

        let state = SessionDecision.applyLoginError(.rateLimited(retryAfter: nil, detail: "limit"), now: 10)
        #expect(state.rateLimit == nil)
        #expect(state.isSubmitDisabled(at: 10) == false)
        #expect(state.errorMessage != nil)
    }

    @Test("two-factor code validation accepts 6 digits or xxxx-xxxx recovery code")
    func twoFactorValidation() {
        #expect(SessionDecision.isValidTwoFactorCode("123456", recovery: false) == true)
        #expect(SessionDecision.isValidTwoFactorCode(" 123456 ", recovery: false) == true)
        #expect(SessionDecision.isValidTwoFactorCode("12345", recovery: false) == false)
        #expect(SessionDecision.isValidTwoFactorCode("1234567", recovery: false) == false)
        #expect(SessionDecision.isValidTwoFactorCode("12345a", recovery: false) == false)

        #expect(SessionDecision.isValidTwoFactorCode("ab12-cd34", recovery: true) == true)
        #expect(SessionDecision.isValidTwoFactorCode(" AB12-CD34 ", recovery: true) == true)
        #expect(SessionDecision.isValidTwoFactorCode("ab12cd34", recovery: true) == false)
        #expect(SessionDecision.isValidTwoFactorCode("ab1-cd34", recovery: true) == false)
        #expect(SessionDecision.isValidTwoFactorCode("ab12-cd345", recovery: true) == false)
        #expect(SessionDecision.isValidTwoFactorCode("ab1!-cd34", recovery: true) == false)
    }

    @Test("2FA 401 with 'start again' returns to step 1 with server message")
    func twoFactorExpiredChallenge() {
        let state = SessionDecision.applyTwoFactorError(
            .unauthorized(code: nil, detail: "Challenge expired, please start again."),
            useRecoveryCode: false,
            now: 50
        )
        #expect(state.step == .credentials)
        #expect(state.errorMessage == "Challenge expired, please start again.")
        #expect(state.focusField == .username)
        #expect(state.selectPassword == false)
    }

    @Test("2FA 401 wrong code stays on 2FA step with 'That code isn't right'")
    func twoFactorWrongCode() {
        let state = SessionDecision.applyTwoFactorError(
            .unauthorized(code: nil, detail: "Invalid code"),
            useRecoveryCode: true,
            now: 50
        )
        #expect(state.step == .twoFactor(useRecoveryCode: true))
        #expect(state.errorMessage == "That code isn't right")
        #expect(state.focusField == .twoFactorCode)
    }

    @Test("2FA 429 starts countdown and stays on 2FA step")
    func twoFactorRateLimited() {
        let state = SessionDecision.applyTwoFactorError(
            .rateLimited(retryAfter: 12, detail: "Too many"),
            useRecoveryCode: false,
            now: 20
        )
        #expect(state.step == .twoFactor(useRecoveryCode: false))
        #expect(state.rateLimit?.retryAfterSeconds == 12)
        #expect(state.isSubmitDisabled(at: 20) == true)
        #expect(state.errorMessage == "Too many attempts; try again in 12 s")
    }
}

// MARK: - 401 / 4401 handling (AC-217)

@Suite("401 and WebSocket 4401 invalidation (AC-217)")
struct SessionInvalidationTests {
    @Test("shouldInvalidateSession matches HTTP 401 auth_required/nil and WS 4401 only")
    func invalidationPredicates() {
        #expect(SessionDecision.shouldInvalidateSession(httpError: .unauthorized(code: "auth_required", detail: "x")) == true)
        #expect(SessionDecision.shouldInvalidateSession(httpError: .unauthorized(code: nil, detail: "x")) == true)
        #expect(SessionDecision.shouldInvalidateSession(httpError: .unauthorized(code: "other_code", detail: "x")) == false)
        #expect(SessionDecision.shouldInvalidateSession(httpError: .forbidden(code: "2fa_required", detail: "x")) == false)
        #expect(SessionDecision.shouldInvalidateSession(httpError: .serverError(status: 500, detail: "x")) == false)

        #expect(SessionDecision.shouldInvalidateSession(webSocketCloseCode: 4401) == true)
        #expect(SessionDecision.shouldInvalidateSession(webSocketCloseCode: 4403) == false)
        #expect(SessionDecision.shouldInvalidateSession(webSocketCloseCode: 1000) == false)
        #expect(SessionDecision.shouldInvalidateSession(webSocketCloseCode: 1008) == false)
    }

    @Test("handleInvalidation clears session, saves route, and does not loop when already signed out")
    func invalidationNoLoop() {
        let first = SessionDecision.handleInvalidation(
            currentlySignedIn: true,
            currentRoute: "playback/c1/1700000000",
            previousSavedRoute: nil
        )
        #expect(first.closeAllSockets == true)
        #expect(first.deleteStoredSession == true)
        #expect(first.transitionToSignIn == true)
        #expect(first.savedRoute == "playback/c1/1700000000")

        // Second concurrent/re-entrant 401/4401 while already signed out must not loop or overwrite saved route
        let second = SessionDecision.handleInvalidation(
            currentlySignedIn: false,
            currentRoute: "live/c1",
            previousSavedRoute: first.savedRoute
        )
        #expect(second.closeAllSockets == false)
        #expect(second.deleteStoredSession == false)
        #expect(second.transitionToSignIn == false)
        #expect(second.savedRoute == "playback/c1/1700000000")
    }
}

// MARK: - Token redaction, Set-Cookie, and Keychain policy (AC-205, AC-234)

@Suite("Token redaction, Set-Cookie, and Keychain policy (AC-205, AC-234)")
struct SessionTokenAndPolicyTests {
    @Test("fail-closed Keychain policy uses legacy keychain with DR ACL and 2s timeout")
    func failClosedPolicyDefaults() {
        let policy = KeychainPolicy.failClosedDefault
        #expect(policy.service == "com.sentineleye.session")
        #expect(policy.account == "session")
        #expect(policy.useDataProtectionKeychain == false)
        #expect(policy.requiresDesignatedRequirementACL == true)
        #expect(policy.readTimeoutSeconds == 2.0)
    }

    @Test("SessionToken rejects empty, whitespace, semicolon, and control chars")
    func tokenValidation() {
        #expect(SessionToken(rawValue: "") == nil)
        #expect(SessionToken(rawValue: "   ") == nil)
        #expect(SessionToken(rawValue: "abc def") == nil)
        #expect(SessionToken(rawValue: "abc;Path=/") == nil)
        #expect(SessionToken(rawValue: "abc\r\n") == nil)
        #expect(SessionToken(rawValue: "tok_valid_123.XYZ") != nil)
    }

    @Test("SessionToken and KeychainError never leak token value in description or mirror")
    func tokenRedaction() {
        let secret = "super-secret-session-token-9f8e7d6c"
        let token = SessionToken(rawValue: secret)!
        #expect(!String(describing: token).contains(secret))
        #expect(!String(reflecting: token).contains(secret))
        let mirrorValues = Mirror(reflecting: token).children.map { "\($0.value)" }.joined(separator: " ")
        #expect(!mirrorValues.contains(secret))

        for error: KeychainError in [.itemNotFound, .timedOut, .locked, .accessDenied, .corruptData, .osStatus(-25300)] {
            #expect(!error.description.isEmpty)
            #expect(!error.debugDescription.isEmpty)
            #expect(!error.description.contains(secret))
        }
    }

    @Test("SetCookieParser extracts se_session case-insensitively and ignores unrelated cookies")
    func setCookieParsing() {
        let token = SetCookieParser.extractSessionToken(from: [
            "set-cookie": "se_session=abc123XYZ; Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000",
        ])
        #expect(token?.rawValue == "abc123XYZ")

        let absent = SetCookieParser.extractSessionToken(from: [
            "Set-Cookie": "other=value; Path=/",
        ])
        #expect(absent == nil)

        let cleared = SetCookieParser.extractSessionToken(from: [
            "Set-Cookie": "se_session=; Path=/; Max-Age=0",
        ])
        #expect(cleared == nil)

        let fromLines = SetCookieParser.extractSessionToken(fromSetCookieLines: [
            "theme=dark; Path=/",
            "se_session=refreshed_tok_456; Path=/; HttpOnly",
        ])
        #expect(fromLines?.rawValue == "refreshed_tok_456")
    }
}

// MARK: - SessionStoreCore fail-closed Keychain behavior (AC-205, AC-217, AC-234)

@Suite("SessionStoreCore fail-closed Keychain (AC-205, AC-217, AC-234)")
struct SessionStoreCoreTests {
    @Test("two reads of a valid stored token are idempotent")
    func idempotentLoad() async {
        let keychain = FakeKeychain()
        await keychain.seed(value: "tok_idempotent_1")
        let store = SessionStoreCore(keychain: keychain)

        let first = await store.loadStoredSession()
        let second = await store.loadStoredSession()
        #expect(first.token?.rawValue == "tok_idempotent_1")
        #expect(first.error == nil)
        #expect(second.token == first.token)
        #expect(await store.isSignedIn == true)
    }

    @Test("Keychain read blocking longer than 2s times out fail-closed without hanging")
    func readTimeoutFailClosed() async {
        let keychain = FakeKeychain()
        await keychain.seed(value: "tok_never_returned")
        await keychain.setReadDelay(30_000_000_000) // 30 s
        let policy = KeychainPolicy(readTimeoutSeconds: 0.2)
        let store = SessionStoreCore(keychain: keychain, policy: policy)

        let start = ContinuousClock.now
        let result = await store.loadStoredSession()
        let elapsed = start.duration(to: .now)

        #expect(result.token == nil)
        #expect(result.error == .timedOut)
        #expect(await store.isSignedIn == false)
        // Far under the 30 s read delay. The full suite can starve the thread pool for seconds on a CI
        // runner (2.9 s seen), so this only proves the call did not wait for the read.
        #expect(elapsed < .seconds(10))
    }

    @Test("Keychain read error deletes stored item and returns signed out")
    func readErrorDeletesItem() async {
        let keychain = FakeKeychain()
        await keychain.seed(value: "tok_unreadable")
        await keychain.setReadError(.locked)
        let store = SessionStoreCore(keychain: keychain)

        let result = await store.loadStoredSession()
        #expect(result.token == nil)
        #expect(result.error == .locked)
        #expect(await store.isSignedIn == false)
        #expect(await keychain.deleteCalls.count == 1)
    }

    @Test("corrupt stored token is deleted and treated as signed out")
    func corruptTokenDeleted() async {
        let keychain = FakeKeychain()
        await keychain.seed(value: "bad token;with spaces")
        let store = SessionStoreCore(keychain: keychain)

        let result = await store.loadStoredSession()
        #expect(result.token == nil)
        #expect(result.error == .corruptData)
        #expect(await keychain.storedValue() == nil)
        #expect(await store.isSignedIn == false)
    }

    @Test("Keychain write failure keeps session in memory and returns exact AC-234 warning")
    func writeFailureKeepsInMemory() async {
        let keychain = FakeKeychain()
        await keychain.setWriteError(.osStatus(-25299))
        let store = SessionStoreCore(keychain: keychain)
        let token = SessionToken(rawValue: "tok_memory_only")!

        let warning = await store.saveSession(token)
        #expect(warning == "Couldn't save your sign-in on this Mac")
        #expect(await store.lastWarning == "Couldn't save your sign-in on this Mac")
        #expect(await store.currentToken == token)
        #expect(await store.isSignedIn == true)
    }

    @Test("Set-Cookie refresh replaces stored value and skips write when unchanged")
    func setCookieRefresh() async {
        let keychain = FakeKeychain()
        let store = SessionStoreCore(keychain: keychain)

        let changed1 = await store.applySetCookie(from: ["Set-Cookie": "se_session=tok_v1; Path=/"])
        #expect(changed1 == true)
        #expect(await store.currentToken?.rawValue == "tok_v1")
        #expect(await keychain.storedValue() == "tok_v1")

        let unchanged = await store.applySetCookie(from: ["Set-Cookie": "se_session=tok_v1; Path=/"])
        #expect(unchanged == false)
        #expect(await keychain.writeCalls.count == 1)

        let changed2 = await store.applySetCookie(from: ["Set-Cookie": "se_session=tok_v2; Path=/"])
        #expect(changed2 == true)
        #expect(await store.currentToken?.rawValue == "tok_v2")
        #expect(await keychain.storedValue() == "tok_v2")
    }

    @Test("signOut clears token and closes sockets even when logout and Keychain delete fail")
    func signOutIgnoresErrors() async {
        let keychain = FakeKeychain()
        await keychain.seed(value: "tok_to_clear")
        await keychain.setDeleteError(.locked)
        let store = SessionStoreCore(keychain: keychain)
        _ = await store.loadStoredSession()

        let log = EventLog()
        await store.signOut(
            logout: {
                await log.record("logout")
                throw APIError.serverError(status: 500, detail: "down")
            },
            closeAllSockets: {
                await log.record("close")
            }
        )

        #expect(await store.currentToken == nil)
        #expect(await store.isSignedIn == false)
        #expect(await keychain.deleteCalls.count == 1)
        let events = await log.events
        #expect(events == ["logout", "close"])
    }

    @Test("handleUnauthorized closes sockets, deletes item, saves route, and does not loop")
    func handleUnauthorizedSavesRouteOnce() async {
        let keychain = FakeKeychain()
        let store = SessionStoreCore(keychain: keychain)
        let token = SessionToken(rawValue: "tok_active")!
        _ = await store.saveSession(token)

        let log = EventLog()
        let handledFirst = await store.handleUnauthorized(currentRoute: "events") {
            await log.record("close")
        }
        #expect(handledFirst == true)
        #expect(await store.currentToken == nil)
        #expect(await keychain.storedValue() == nil)
        #expect(await log.events == ["close"])

        // Second call while signed out must be a no-op
        let handledSecond = await store.handleUnauthorized(currentRoute: "live/c1") {
            await log.record("close-again")
        }
        #expect(handledSecond == false)
        #expect(await log.events == ["close"])

        // Route restored once after re-sign-in
        #expect(await store.consumeSavedRoute() == "events")
        #expect(await store.consumeSavedRoute() == nil)
    }
}
