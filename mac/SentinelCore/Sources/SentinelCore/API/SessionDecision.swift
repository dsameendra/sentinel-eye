// Pure launch/sign-in/2FA decision tree, rate-limit countdowns, token redaction,
// Set-Cookie parsing, and fail-closed Keychain SessionStoreCore actor (U-27).

import Foundation

/// Constants shared by session storage, cookies, and Keychain policy.
public enum SessionConstants {
    public static let keychainService: String = "com.sentineleye.session"
    public static let keychainAccount: String = "session"
    public static let sessionCookieName: String = "se_session"
    public static let keychainReadTimeoutSeconds: Double = 2.0
}

/// Errors produced when reading, writing, or deleting the stored session item.
/// Descriptions never contain token bytes.
public enum KeychainError: Error, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case itemNotFound
    case timedOut
    case locked
    case accessDenied
    case corruptData
    case osStatus(Int32)

    public var description: String {
        switch self {
        case .itemNotFound:
            return "Keychain item not found"
        case .timedOut:
            return "Keychain read timed out"
        case .locked:
            return "Keychain is locked"
        case .accessDenied:
            return "Keychain access denied"
        case .corruptData:
            return "Stored session token is corrupt"
        case let .osStatus(status):
            return "Keychain error (OSStatus \(status))"
        }
    }

    public var debugDescription: String { description }
}

/// Policy governing how the macOS app stores its session token in Keychain.
public struct KeychainPolicy: Equatable, Sendable {
    public let service: String
    public let account: String
    public let useDataProtectionKeychain: Bool
    public let requiresDesignatedRequirementACL: Bool
    public let readTimeoutSeconds: Double

    public init(
        service: String = SessionConstants.keychainService,
        account: String = SessionConstants.keychainAccount,
        useDataProtectionKeychain: Bool = false,
        requiresDesignatedRequirementACL: Bool = true,
        readTimeoutSeconds: Double = SessionConstants.keychainReadTimeoutSeconds
    ) {
        self.service = service
        self.account = account
        self.useDataProtectionKeychain = useDataProtectionKeychain
        self.requiresDesignatedRequirementACL = requiresDesignatedRequirementACL
        self.readTimeoutSeconds = readTimeoutSeconds
    }

    /// Fail-closed default per AC-234: legacy file-based keychain with DR-bound ACL, no data-protection flag.
    public static let failClosedDefault = KeychainPolicy()
}

/// Abstraction over Keychain storage so ``SessionStoreCore`` is unit-testable without touching the login keychain.
public protocol KeychainStoring: Sendable {
    func read(service: String, account: String) async throws -> String?
    func write(_ value: String, service: String, account: String) async throws
    func delete(service: String, account: String) async throws
}

/// Validated session cookie value whose descriptions and mirror always redact the raw token.
public struct SessionToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let rawValue: String

    public init?(rawValue: String) {
        guard !rawValue.isEmpty else { return nil }
        for scalar in rawValue.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F || scalar == ";" {
                return nil
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
        }
        self.rawValue = rawValue
    }

    public var description: String { "SessionToken(<redacted>)" }
    public var debugDescription: String { "SessionToken(<redacted>)" }

    public var customMirror: Mirror {
        Mirror(self, children: ["rawValue": "<redacted>"], displayStyle: .struct)
    }
}

/// Extracts `se_session` tokens from HTTP `Set-Cookie` headers.
public enum SetCookieParser {
    public static func extractSessionToken(
        from headers: [String: String],
        cookieName: String = SessionConstants.sessionCookieName
    ) -> SessionToken? {
        var lines: [String] = []
        for (key, value) in headers.sorted(by: { $0.key < $1.key }) where key.lowercased() == "set-cookie" {
            lines.append(contentsOf: value.split(whereSeparator: \.isNewline).map(String.init))
        }
        return extractSessionToken(fromSetCookieLines: lines, cookieName: cookieName)
    }

    public static func extractSessionToken(
        fromSetCookieLines lines: [String],
        cookieName: String = SessionConstants.sessionCookieName
    ) -> SessionToken? {
        var matched: SessionToken?
        var sawCookie = false
        for line in lines {
            guard let firstPart = line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first,
                  let eqIndex = firstPart.firstIndex(of: "=") else {
                continue
            }
            let name = firstPart[..<eqIndex].trimmingCharacters(in: .whitespaces)
            guard name == cookieName else { continue }
            sawCookie = true
            let value = firstPart[firstPart.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)
            matched = SessionToken(rawValue: value)
        }
        return sawCookie ? matched : nil
    }
}

/// Outcome of the launch decision tree evaluated from `GET /api/auth/me`.
public enum LaunchOutcome: Equatable, Sendable {
    case shellSignInOff(MeDTO)
    case shellAuthenticated(MeDTO)
    case forceTwoFactor(MeDTO?)
    case signIn(clearStoredSession: Bool, message: String?)
    case backendRejectedApp
    case serverUnreachable(message: String)
}

/// Error input to the launch decision tree.
public enum LaunchInputError: Equatable, Sendable {
    case api(APIError)
    case network(String)
    case timedOut
}

/// Side effects to perform when a session is invalidated by HTTP 401 or WebSocket 4401.
public struct InvalidationAction: Equatable, Sendable {
    public let closeAllSockets: Bool
    public let deleteStoredSession: Bool
    public let transitionToSignIn: Bool
    public let savedRoute: String?

    public init(
        closeAllSockets: Bool,
        deleteStoredSession: Bool,
        transitionToSignIn: Bool,
        savedRoute: String?
    ) {
        self.closeAllSockets = closeAllSockets
        self.deleteStoredSession = deleteStoredSession
        self.transitionToSignIn = transitionToSignIn
        self.savedRoute = savedRoute
    }
}

/// Current authentication step in the sign-in flow.
public enum AuthStep: Equatable, Sendable {
    case credentials
    case twoFactor(useRecoveryCode: Bool)
    case authenticated
    case signInOff
}

/// Request body for `POST /api/auth/login`. Always sends `remember: true` and redacts `password`.
public struct LoginRequestBody: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let username: String
    public let password: String
    public let remember: Bool

    public init(username: String, password: String) {
        self.username = username
        self.password = password
        self.remember = true
    }

    enum CodingKeys: String, CodingKey {
        case username
        case password
        case remember
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.username = try container.decode(String.self, forKey: .username)
        self.password = try container.decode(String.self, forKey: .password)
        self.remember = true
    }

    public var description: String {
        "LoginRequestBody(username: \(username), password: <redacted>, remember: \(remember))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "username": username,
            "password": "<redacted>",
            "remember": remember,
        ], displayStyle: .struct)
    }
}

/// Logical focus target for the sign-in and 2FA screens.
public enum SignInFocusField: Equatable, Sendable {
    case username
    case password
    case twoFactorCode
}

/// Countdown state derived from an HTTP 429 `Retry-After` header.
public struct RateLimitCountdown: Equatable, Sendable {
    public let retryAfterSeconds: Int
    public let expiresAt: Double

    public init?(retryAfter: Int?, now: Double) {
        guard let retryAfter, retryAfter > 0 else { return nil }
        self.retryAfterSeconds = retryAfter
        self.expiresAt = now + Double(retryAfter)
    }

    public func remainingSeconds(at now: Double) -> Int {
        let remaining = expiresAt - now
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining))
    }

    public func isExpired(at now: Double) -> Bool {
        now >= expiresAt
    }

    public func message(at now: Double) -> String {
        "Too many attempts; try again in \(remainingSeconds(at: now)) s"
    }
}

/// UI state produced by sign-in / 2FA transitions.
public struct SignInState: Equatable, Sendable {
    public var step: AuthStep
    public var errorMessage: String?
    public var focusField: SignInFocusField?
    public var selectPassword: Bool
    public var rateLimit: RateLimitCountdown?

    public init(
        step: AuthStep = .credentials,
        errorMessage: String? = nil,
        focusField: SignInFocusField? = nil,
        selectPassword: Bool = false,
        rateLimit: RateLimitCountdown? = nil
    ) {
        self.step = step
        self.errorMessage = errorMessage
        self.focusField = focusField
        self.selectPassword = selectPassword
        self.rateLimit = rateLimit
    }

    public func isSubmitDisabled(at now: Double) -> Bool {
        guard let rateLimit else { return false }
        return !rateLimit.isExpired(at: now)
    }

    public mutating func tick(at now: Double) {
        guard let rateLimit else { return }
        if rateLimit.isExpired(at: now) {
            self.rateLimit = nil
            self.errorMessage = nil
        } else {
            self.errorMessage = rateLimit.message(at: now)
        }
    }
}

/// Pure decision functions for session launch, sign-in, 2FA, and invalidation.
public enum SessionDecision {
    public static func launch(me: MeDTO, hadStoredSession: Bool) -> LaunchOutcome {
        if !me.authEnabled {
            if me.via == "none" {
                return .shellSignInOff(me)
            }
            return .backendRejectedApp
        }

        if me.via == "session" || me.via == "bypass" {
            if me.limited {
                return .forceTwoFactor(me)
            }
            return .shellAuthenticated(me)
        }

        return .signIn(clearStoredSession: hadStoredSession, message: nil)
    }

    public static func launch(error: LaunchInputError, hadStoredSession: Bool) -> LaunchOutcome {
        switch error {
        case let .api(apiError):
            switch apiError {
            case .unauthorized:
                return .signIn(clearStoredSession: hadStoredSession, message: nil)
            case let .forbidden(code, _) where code == "2fa_required":
                return .forceTwoFactor(nil)
            default:
                return .serverUnreachable(message: apiError.detail)
            }
        case let .network(message):
            return .serverUnreachable(message: message)
        case .timedOut:
            return .serverUnreachable(message: "Connection to Sentinel Eye timed out.")
        }
    }

    public static func shouldInvalidateSession(httpError: APIError) -> Bool {
        if case let .unauthorized(code, _) = httpError {
            return code == nil || code == "auth_required"
        }
        return false
    }

    public static func shouldInvalidateSession(webSocketCloseCode: Int) -> Bool {
        webSocketCloseCode == 4401
    }

    public static func handleInvalidation(
        currentlySignedIn: Bool,
        currentRoute: String?,
        previousSavedRoute: String?
    ) -> InvalidationAction {
        guard currentlySignedIn else {
            return InvalidationAction(
                closeAllSockets: false,
                deleteStoredSession: false,
                transitionToSignIn: false,
                savedRoute: previousSavedRoute
            )
        }
        return InvalidationAction(
            closeAllSockets: true,
            deleteStoredSession: true,
            transitionToSignIn: true,
            savedRoute: previousSavedRoute ?? sanitizeSavedRoute(currentRoute)
        )
    }

    /// Accepts safe app routes (with or without a single leading `/`, matching hash-router paths
    /// used in tests) and drops scheme-bearing, protocol-relative, control-char, or auth routes.
    static func sanitizeSavedRoute(_ route: String?) -> String? {
        guard let route, !route.isEmpty, route.utf8.count <= 256 else { return nil }
        if route.hasPrefix("//") { return nil }
        for scalar in route.unicodeScalars {
            if scalar == ":" || scalar == "\\" || scalar.value <= 0x20 || scalar.value == 0x7F {
                return nil
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
        }
        let normalized = (route.hasPrefix("/") ? String(route.dropFirst()) : route).lowercased()
        let rootSegment = normalized.split(separator: "/", maxSplits: 1).first.map(String.init) ?? normalized
        if rootSegment == "login" || rootSegment == "signin" || rootSegment == "logout" {
            return nil
        }
        return route
    }

    public static func validateCredentials(username: String, password: String) -> String? {
        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty {
            return "Enter your username and password."
        }
        return nil
    }

    public static func isValidTwoFactorCode(_ input: String, recovery: Bool) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !recovery {
            return trimmed.utf8.count == 6 && trimmed.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
        }
        let bytes = Array(trimmed.utf8)
        guard bytes.count == 9, bytes[4] == 0x2D else { return false }
        for (index, byte) in bytes.enumerated() where index != 4 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isUpper = byte >= 0x41 && byte <= 0x5A
            let isLower = byte >= 0x61 && byte <= 0x7A
            if !(isDigit || isUpper || isLower) {
                return false
            }
        }
        return true
    }

    public static func applyLoginError(_ error: APIError, now: Double) -> SignInState {
        switch error {
        case .unauthorized:
            return SignInState(
                step: .credentials,
                errorMessage: "Wrong username or password",
                focusField: .password,
                selectPassword: true
            )
        case let .httpError(status, _, _) where status == 409:
            return SignInState(
                step: .signInOff,
                errorMessage: "Sign-in is off"
            )
        case let .rateLimited(retryAfter, detail):
            if let countdown = RateLimitCountdown(retryAfter: retryAfter, now: now) {
                return SignInState(
                    step: .credentials,
                    errorMessage: countdown.message(at: now),
                    focusField: .password,
                    rateLimit: countdown
                )
            }
            return SignInState(
                step: .credentials,
                errorMessage: detail.isEmpty ? "Too many attempts; try again shortly." : detail,
                focusField: .password
            )
        default:
            return SignInState(
                step: .credentials,
                errorMessage: error.detail
            )
        }
    }

    public static func applyTwoFactorError(_ error: APIError, useRecoveryCode: Bool, now: Double) -> SignInState {
        switch error {
        case let .unauthorized(_, detail):
            if detail.lowercased().contains("start again") {
                return SignInState(
                    step: .credentials,
                    errorMessage: detail,
                    focusField: .username,
                    selectPassword: false
                )
            }
            return SignInState(
                step: .twoFactor(useRecoveryCode: useRecoveryCode),
                errorMessage: "That code isn't right",
                focusField: .twoFactorCode
            )
        case let .httpError(status, _, _) where status == 409:
            return SignInState(
                step: .signInOff,
                errorMessage: "Sign-in is off"
            )
        case let .rateLimited(retryAfter, detail):
            if let countdown = RateLimitCountdown(retryAfter: retryAfter, now: now) {
                return SignInState(
                    step: .twoFactor(useRecoveryCode: useRecoveryCode),
                    errorMessage: countdown.message(at: now),
                    focusField: .twoFactorCode,
                    rateLimit: countdown
                )
            }
            return SignInState(
                step: .twoFactor(useRecoveryCode: useRecoveryCode),
                errorMessage: detail.isEmpty ? "Too many attempts; try again shortly." : detail,
                focusField: .twoFactorCode
            )
        default:
            return SignInState(
                step: .twoFactor(useRecoveryCode: useRecoveryCode),
                errorMessage: error.detail,
                focusField: .twoFactorCode
            )
        }
    }
}

/// Result of attempting to load a persisted session from Keychain.
public struct SessionLoadResult: Equatable, Sendable {
    public let token: SessionToken?
    public let warning: String?
    public let error: KeychainError?

    public init(token: SessionToken?, warning: String? = nil, error: KeychainError? = nil) {
        self.token = token
        self.warning = warning
        self.error = error
    }
}

/// One-shot race box so a blocking Keychain read cannot stall past ``KeychainPolicy/readTimeoutSeconds``.
private final class RaceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var resumed = false

    func install(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func resolve(_ value: T) {
        lock.lock()
        guard !resumed, let continuation else {
            lock.unlock()
            return
        }
        resumed = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: value)
    }
}

/// Fail-closed Keychain session state machine backing the app-target ``SessionStore``.
public actor SessionStoreCore {
    public static let saveFailureWarning = "Couldn't save your sign-in on this Mac"

    public let policy: KeychainPolicy
    public private(set) var currentToken: SessionToken?
    public private(set) var lastWarning: String?
    public private(set) var savedRoute: String?

    public var isSignedIn: Bool {
        currentToken != nil
    }

    private let keychain: any KeychainStoring

    public init(keychain: any KeychainStoring, policy: KeychainPolicy = .failClosedDefault) {
        self.keychain = keychain
        self.policy = policy
    }

    public func loadStoredSession() async -> SessionLoadResult {
        let outcome = await readWithTimeout()
        switch outcome {
        case .timedOut:
            currentToken = nil
            return SessionLoadResult(token: nil, error: .timedOut)
        case let .success(raw):
            guard let raw else {
                currentToken = nil
                return SessionLoadResult(token: nil, error: nil)
            }
            guard let token = SessionToken(rawValue: raw) else {
                currentToken = nil
                try? await keychain.delete(service: policy.service, account: policy.account)
                return SessionLoadResult(token: nil, error: .corruptData)
            }
            currentToken = token
            return SessionLoadResult(token: token, error: nil)
        case let .failure(error):
            currentToken = nil
            if error == .itemNotFound {
                return SessionLoadResult(token: nil, error: nil)
            }
            try? await keychain.delete(service: policy.service, account: policy.account)
            return SessionLoadResult(token: nil, error: error)
        }
    }

    public func saveSession(_ token: SessionToken) async -> String? {
        currentToken = token
        do {
            try await keychain.write(token.rawValue, service: policy.service, account: policy.account)
            lastWarning = nil
            return nil
        } catch {
            lastWarning = Self.saveFailureWarning
            return Self.saveFailureWarning
        }
    }

    public func applySetCookie(from headers: [String: String]) async -> Bool {
        guard let token = SetCookieParser.extractSessionToken(from: headers) else {
            return false
        }
        guard token != currentToken else {
            return false
        }
        _ = await saveSession(token)
        return true
    }

    public var cookieHeader: String? {
        currentToken.map { "\(SessionConstants.sessionCookieName)=\($0.rawValue)" }
    }

    /// Stores a refreshed cookie only while the session that asked for it is still the current one. Comparing and
    /// setting the token happen without a suspension in between, so no other answer can slip in.
    public func applySetCookie(from headers: [String: String], sentCookie: String?) async -> Bool {
        guard cookieHeader == sentCookie else { return false }
        return await applySetCookie(from: headers)
    }

    public enum Invalidation: Equatable, Sendable {
        case ended
        /// The answer belongs to a session that has been replaced or ended since.
        case stale
        /// The request carried no cookie and there still is none.
        case noSession
    }

    /// `handleUnauthorized`, only for the session that `sentCookie` belongs to.
    public func invalidate(
        sentCookie: String?,
        currentRoute: String?,
        closeAllSockets: @Sendable () async -> Void
    ) async -> Invalidation {
        guard cookieHeader == sentCookie else { return .stale }
        return await handleUnauthorized(currentRoute: currentRoute, closeAllSockets: closeAllSockets) ? .ended : .noSession
    }

    public func clearSession() async {
        currentToken = nil
        try? await keychain.delete(service: policy.service, account: policy.account)
    }

    public func signOut(
        logout: @Sendable () async throws -> Void,
        closeAllSockets: @Sendable () async -> Void
    ) async {
        try? await logout()
        await closeAllSockets()
        await clearSession()
    }

    public func handleUnauthorized(
        currentRoute: String? = nil,
        closeAllSockets: @Sendable () async -> Void
    ) async -> Bool {
        let action = SessionDecision.handleInvalidation(
            currentlySignedIn: isSignedIn,
            currentRoute: currentRoute,
            previousSavedRoute: savedRoute
        )
        guard action.transitionToSignIn else {
            return false
        }
        // Clear in-memory token synchronously before awaiting sockets so concurrent
        // 401/4401 calls re-entering the actor observe isSignedIn == false.
        currentToken = nil
        savedRoute = action.savedRoute
        await closeAllSockets()
        try? await keychain.delete(service: policy.service, account: policy.account)
        return true
    }

    public func consumeSavedRoute() -> String? {
        let route = savedRoute
        savedRoute = nil
        return route
    }

    private enum ReadOutcome: Sendable {
        case success(String?)
        case failure(KeychainError)
        case timedOut
    }

    private func readWithTimeout() async -> ReadOutcome {
        let keychain = self.keychain
        let service = policy.service
        let account = policy.account
        let rawTimeout = policy.readTimeoutSeconds
        let clampedTimeout = rawTimeout.isFinite ? min(max(0, rawTimeout), 60) : SessionConstants.keychainReadTimeoutSeconds
        let timeoutNanos = UInt64(clampedTimeout * 1_000_000_000)
        let box = RaceBox<ReadOutcome>()

        return await withCheckedContinuation { continuation in
            box.install(continuation)

            let readTask = Task<Void, Never> {
                do {
                    let value = try await keychain.read(service: service, account: account)
                    box.resolve(.success(value))
                } catch let error as KeychainError {
                    box.resolve(.failure(error))
                } catch {
                    box.resolve(.failure(.accessDenied))
                }
            }

            let timeoutTask = Task<Void, Never> {
                do {
                    try await Task.sleep(nanoseconds: timeoutNanos)
                } catch {
                    return
                }
                readTask.cancel()
                box.resolve(.timedOut)
            }

            Task<Void, Never> {
                await readTask.value
                timeoutTask.cancel()
            }
        }
    }
}
