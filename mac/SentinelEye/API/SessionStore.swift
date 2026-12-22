// Main-actor observable wrapper around SessionStoreCore, Keychain, and APIClient (U-27).
// Drives launch decisions, sign-in, 2FA verification, sign-out, 401/4401 handling,
// Set-Cookie refresh, and rate-limit countdown timers. Never logs secrets or tokens.

import Foundation
import Observation
import SentinelCore

@MainActor
@Observable
public final class SessionStore {
    public let core: SessionStoreCore
    public let apiClient: APIClient

    public private(set) var launchOutcome: LaunchOutcome?
    public private(set) var currentUser: MeDTO?
    public private(set) var signInState: SignInState = SignInState()
    public private(set) var isSubmitting: Bool = false
    public private(set) var storageWarning: String?
    public private(set) var pendingRoute: String?

    private let closeAllSockets: @Sendable () async -> Void
    private let clock: @Sendable () -> Double
    private var countdownTask: Task<Void, Never>?

    public init(
        apiClient: APIClient,
        keychain: any KeychainStoring = Keychain(),
        policy: KeychainPolicy = .failClosedDefault,
        closeAllSockets: @escaping @Sendable () async -> Void = {},
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.apiClient = apiClient
        self.core = SessionStoreCore(keychain: keychain, policy: policy)
        self.closeAllSockets = closeAllSockets
        self.clock = clock
    }

    public func currentCookieHeader() async -> String? {
        guard let token = await core.currentToken else { return nil }
        return "\(SessionConstants.sessionCookieName)=\(token.rawValue)"
    }

    @discardableResult
    public func bootstrap() async -> LaunchOutcome {
        let loadResult = await core.loadStoredSession()
        storageWarning = loadResult.warning
        let hadStoredSession = loadResult.token != nil
        let cookie = loadResult.token.map { "\(SessionConstants.sessionCookieName)=\($0.rawValue)" }

        let outcome: LaunchOutcome
        do {
            let response = try await apiClient.send(.authMe, cookie: cookie)
            _ = await core.applySetCookie(from: response.headers)
            if let lastWarning = await core.lastWarning {
                storageWarning = lastWarning
            }
            let me = try JSONDecoder().decode(MeDTO.self, from: response.body)
            outcome = SessionDecision.launch(me: me, hadStoredSession: hadStoredSession)
        } catch let error as APIError {
            outcome = SessionDecision.launch(error: .api(error), hadStoredSession: hadStoredSession)
        } catch let error as DecodingError {
            outcome = SessionDecision.launch(
                error: .api(.decodingError("unexpected /api/auth/me response (\(error.localizedDescription))")),
                hadStoredSession: hadStoredSession
            )
        } catch {
            outcome = SessionDecision.launch(
                error: .network("Couldn't reach the Sentinel Eye backend."),
                hadStoredSession: hadStoredSession
            )
        }

        await applyLaunchOutcome(outcome)
        return outcome
    }

    public func submitCredentials(username: String, password: String) async {
        let now = clock()
        guard !isSubmitting, !signInState.isSubmitDisabled(at: now) else { return }

        if let validationError = SessionDecision.validateCredentials(username: username, password: password) {
            signInState = SignInState(
                step: .credentials,
                errorMessage: validationError,
                focusField: username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .username : .password,
                selectPassword: false
            )
            return
        }

        isSubmitting = true
        defer { isSubmitting = false }

        do {
            let body = try JSONEncoder().encode(LoginRequestBody(username: username, password: password))
            let response = try await apiClient.send(
                .authLogin,
                headers: ["Content-Type": "application/json"],
                body: body
            )
            _ = await core.applySetCookie(from: response.headers)
            storageWarning = await core.lastWarning

            if Self.requiresTwoFactorChallenge(response.body) {
                cancelCountdown()
                signInState = SignInState(
                    step: .twoFactor(useRecoveryCode: false),
                    errorMessage: nil,
                    focusField: .twoFactorCode
                )
                return
            }

            await completeSignIn()
        } catch let error as APIError {
            applyTransition(SessionDecision.applyLoginError(error, now: clock()))
        } catch {
            applyTransition(SignInState(
                step: .credentials,
                errorMessage: "Couldn't reach the Sentinel Eye backend."
            ))
        }
    }

    public func submitTwoFactor(code: String, useRecoveryCode: Bool) async {
        let now = clock()
        guard !isSubmitting, !signInState.isSubmitDisabled(at: now) else { return }

        guard SessionDecision.isValidTwoFactorCode(code, recovery: useRecoveryCode) else {
            signInState = SignInState(
                step: .twoFactor(useRecoveryCode: useRecoveryCode),
                errorMessage: useRecoveryCode
                    ? "Enter a recovery code in the format xxxx-xxxx."
                    : "Enter the 6-digit code from your authenticator app.",
                focusField: .twoFactorCode
            )
            return
        }

        isSubmitting = true
        defer { isSubmitting = false }

        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: [String: String] = useRecoveryCode ? ["recovery": trimmed] : ["code": trimmed]

        do {
            let body = try JSONEncoder().encode(payload)
            let response = try await apiClient.send(
                .authLoginTotp,
                headers: ["Content-Type": "application/json"],
                body: body,
                cookie: await currentCookieHeader()
            )
            _ = await core.applySetCookie(from: response.headers)
            storageWarning = await core.lastWarning
            await completeSignIn()
        } catch let error as APIError {
            applyTransition(SessionDecision.applyTwoFactorError(error, useRecoveryCode: useRecoveryCode, now: clock()))
        } catch {
            applyTransition(SignInState(
                step: .twoFactor(useRecoveryCode: useRecoveryCode),
                errorMessage: "Couldn't reach the Sentinel Eye backend.",
                focusField: .twoFactorCode
            ))
        }
    }

    public func switchRecoveryMode(_ useRecoveryCode: Bool) {
        let now = clock()
        let activeRateLimit = signInState.rateLimit.flatMap { $0.isExpired(at: now) ? nil : $0 }
        signInState = SignInState(
            step: .twoFactor(useRecoveryCode: useRecoveryCode),
            errorMessage: activeRateLimit?.message(at: now),
            focusField: .twoFactorCode,
            rateLimit: activeRateLimit
        )
    }

    public func backToCredentials() {
        let now = clock()
        let activeRateLimit = signInState.rateLimit.flatMap { $0.isExpired(at: now) ? nil : $0 }
        if activeRateLimit == nil {
            cancelCountdown()
        }
        signInState = SignInState(
            step: .credentials,
            errorMessage: activeRateLimit?.message(at: now),
            focusField: .username,
            rateLimit: activeRateLimit
        )
    }

    public func signOut() async {
        cancelCountdown()
        let cookie = await currentCookieHeader()
        let client = apiClient
        await core.signOut(
            logout: {
                _ = try await client.send(.authLogout, cookie: cookie)
            },
            closeAllSockets: closeAllSockets
        )
        currentUser = nil
        storageWarning = nil
        pendingRoute = nil
        signInState = SignInState(step: .credentials, focusField: .username)
        launchOutcome = .signIn(clearStoredSession: false, message: nil)
    }

    @discardableResult
    public func handleHTTPFailure(_ error: APIError, currentRoute: String? = nil) async -> Bool {
        guard SessionDecision.shouldInvalidateSession(httpError: error) else { return false }
        return await handleInvalidation(currentRoute: currentRoute)
    }

    @discardableResult
    public func handleWebSocketClose(code: Int, currentRoute: String? = nil) async -> Bool {
        guard SessionDecision.shouldInvalidateSession(webSocketCloseCode: code) else { return false }
        return await handleInvalidation(currentRoute: currentRoute)
    }

    public func applyResponseHeaders(_ headers: [String: String]) async {
        _ = await core.applySetCookie(from: headers)
        storageWarning = await core.lastWarning
    }

    public func consumePendingRoute() async -> String? {
        let route = await core.consumeSavedRoute()
        pendingRoute = nil
        return route
    }

    public func isSubmitDisabled() -> Bool {
        isSubmitting || signInState.isSubmitDisabled(at: clock())
    }

    // MARK: - Helpers

    private func handleInvalidation(currentRoute: String?) async -> Bool {
        let handled = await core.handleUnauthorized(currentRoute: currentRoute, closeAllSockets: closeAllSockets)
        guard handled else { return false }
        cancelCountdown()
        currentUser = nil
        pendingRoute = await core.savedRoute
        signInState = SignInState(step: .credentials, focusField: .username)
        launchOutcome = .signIn(clearStoredSession: false, message: nil)
        return true
    }

    private func completeSignIn() async {
        cancelCountdown()
        let cookie = await currentCookieHeader()
        do {
            let me = try await apiClient.me(cookie: cookie)
            let outcome = SessionDecision.launch(me: me, hadStoredSession: cookie != nil)
            await applyLaunchOutcome(outcome)
        } catch let error as APIError {
            if case .unauthorized = error {
                applyTransition(SignInState(
                    step: .credentials,
                    errorMessage: "Signed in, but your session couldn't be verified. Please try again.",
                    focusField: .username
                ))
            } else {
                applyTransition(SessionDecision.applyLoginError(error, now: clock()))
            }
        } catch {
            applyTransition(SignInState(
                step: .credentials,
                errorMessage: "Signed in, but couldn't load your account."
            ))
        }
    }

    private func applyLaunchOutcome(_ outcome: LaunchOutcome) async {
        launchOutcome = outcome
        switch outcome {
        case let .shellSignInOff(me):
            cancelCountdown()
            currentUser = me
            signInState = SignInState(step: .signInOff)
        case let .shellAuthenticated(me):
            cancelCountdown()
            currentUser = me
            signInState = SignInState(step: .authenticated)
            pendingRoute = await core.savedRoute
        case let .forceTwoFactor(me):
            cancelCountdown()
            currentUser = me
            signInState = SignInState(step: .twoFactor(useRecoveryCode: false), focusField: .twoFactorCode)
        case let .signIn(clearStoredSession, message):
            cancelCountdown()
            currentUser = nil
            if clearStoredSession {
                await core.clearSession()
            }
            signInState = SignInState(step: .credentials, errorMessage: message, focusField: .username)
        case .backendRejectedApp, .serverUnreachable:
            cancelCountdown()
            currentUser = nil
        }
    }

    private func applyTransition(_ nextState: SignInState) {
        signInState = nextState
        if nextState.rateLimit != nil {
            startCountdown()
        } else {
            cancelCountdown()
        }
    }

    private func startCountdown() {
        cancelCountdown()
        countdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                let now = self.clock()
                self.signInState.tick(at: now)
                if self.signInState.rateLimit == nil {
                    self.countdownTask = nil
                    return
                }
            }
        }
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
    }

    private static func requiresTwoFactorChallenge(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return (json["totp_required"] as? Bool) == true
    }
}
