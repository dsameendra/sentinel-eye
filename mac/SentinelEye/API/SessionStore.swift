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
    /// Nil until the video engine is up. Every respawn listens on a new port, so the client is replaced while the
    /// session (which may live in memory only when the Keychain refused the write) stays.
    public private(set) var apiClient: APIClient?

    /// Reports every launch-tree answer, from launch, sign-in, sign-out and revocation alike.
    @ObservationIgnored var onLaunchOutcome: ((LaunchOutcome) -> Void)?
    /// The backend failed its hello on a later connection (SEC-a2): the supervisor has to re-evaluate the port.
    @ObservationIgnored var onUnverifiedBackend: (() -> Void)?
    /// Asking who we are was refused because the port's owner couldn't be told. Not a sign of an attack.
    @ObservationIgnored var onUnconfirmedOwner: (() -> Void)?

    public private(set) var launchOutcome: LaunchOutcome? {
        didSet {
            if let launchOutcome { onLaunchOutcome?(launchOutcome) }
        }
    }
    public private(set) var currentUser: MeDTO?
    public private(set) var signInState: SignInState = SignInState()
    public private(set) var isSubmitting: Bool = false
    public private(set) var storageWarning: String?
    public private(set) var pendingRoute: String?

    private let closeAllSockets: @Sendable () async -> Void
    private let clock: @Sendable () -> Double
    private var countdownTask: Task<Void, Never>?
    private var twoFactorChallenge: TwoFactorChallenge?
    private var hasLoadedStoredSession = false

    public init(
        apiClient: APIClient? = nil,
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
        await core.cookieHeader
    }

    /// Points the session at a newly verified backend and asks it who we are.
    public func connect(to client: APIClient) async {
        apiClient = client
        if hasLoadedStoredSession {
            await refresh()
        } else {
            await bootstrap()
        }
    }

    @discardableResult
    public func bootstrap() async -> LaunchOutcome {
        let loadResult = await core.loadStoredSession()
        hasLoadedStoredSession = true
        storageWarning = loadResult.warning
        return await refresh()
    }

    /// Runs the launch decision tree with the session held in memory. Unlike `bootstrap` it never re-reads the
    /// Keychain, which would drop a session whose Keychain write failed.
    @discardableResult
    public func refresh() async -> LaunchOutcome {
        let cookie = await currentCookieHeader()
        let hadStoredSession = cookie != nil
        guard let client = apiClient else {
            return .serverUnreachable(message: "The video engine isn't running.")
        }

        let outcome: LaunchOutcome
        do {
            let response = try await client.send(.authMe, cookie: cookie)
            await applyResponseHeaders(response.headers, sentCookie: cookie)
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
            guard client === apiClient else { return .serverUnreachable(message: "") }
            if reportIfUnverified(error, from: client) { return .serverUnreachable(message: "") }
            if case .ownerUnknown? = error as? VerifiedConnectionError, let onUnconfirmedOwner {
                onUnconfirmedOwner()
                return .serverUnreachable(message: "")
            }
            outcome = SessionDecision.launch(
                error: .network("Couldn't reach the Sentinel Eye backend."),
                hadStoredSession: hadStoredSession
            )
        }

        // The backend was replaced while we waited: its successor gets asked separately.
        guard client === apiClient else { return outcome }
        await applyLaunchOutcome(outcome)
        return outcome
    }

    /// Applies a `me` answer fetched elsewhere, such as at the end of two-factor setup.
    public func adopt(_ me: MeDTO) async {
        await applyLaunchOutcome(SessionDecision.launch(me: me, hadStoredSession: await core.isSignedIn))
    }

    /// True when the hello failed; the owner has been told and the caller should not show its own error.
    @discardableResult
    func reportIfUnverified(_ error: any Error, from client: APIClient) -> Bool {
        guard let error = error as? VerifiedConnectionError, error.failedToProveItself else { return false }
        if client === apiClient { onUnverifiedBackend?() }
        return true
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
            let response = try await requireClient().send(
                .authLogin,
                headers: ["Content-Type": "application/json"],
                body: body
            )
            _ = await core.applySetCookie(from: response.headers)
            storageWarning = await core.lastWarning

            twoFactorChallenge = TwoFactorChallenge.parse(response.body)
            if twoFactorChallenge != nil {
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
            if let apiClient { reportIfUnverified(error, from: apiClient) }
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

        guard let twoFactorChallenge else {
            applyTransition(SignInState(
                step: .credentials,
                errorMessage: "That sign-in took too long; start again",
                focusField: .username
            ))
            return
        }

        do {
            let body = try JSONEncoder().encode(TwoFactorLoginBody(challenge: twoFactorChallenge, code: code))
            let response = try await requireClient().send(
                .authLoginTotp,
                headers: ["Content-Type": "application/json"],
                body: body
            )
            self.twoFactorChallenge = nil
            _ = await core.applySetCookie(from: response.headers)
            storageWarning = await core.lastWarning
            await completeSignIn()
        } catch let error as APIError {
            applyTransition(SessionDecision.applyTwoFactorError(error, useRecoveryCode: useRecoveryCode, now: clock()))
        } catch {
            if let apiClient { reportIfUnverified(error, from: apiClient) }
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
        twoFactorChallenge = nil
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
                _ = try await client?.send(.authLogout, cookie: cookie)
            },
            closeAllSockets: closeAllSockets
        )
        currentUser = nil
        storageWarning = nil
        pendingRoute = nil
        signInState = SignInState(step: .credentials, focusField: .username)
        launchOutcome = .signIn(clearStoredSession: false, message: nil)
    }

    /// Handles an answer that ends or limits the session. `sentCookie` is what the request carried: an answer to a
    /// session that has been replaced since says nothing about the current one.
    @discardableResult
    public func handleHTTPFailure(_ error: APIError, sentCookie: String?, currentRoute: String? = nil) async -> Bool {
        if ForcedTwoFactorCore.requiresForcedTwoFactor(error: error) {
            guard await currentCookieHeader() == sentCookie else { return false }
            await applyLaunchOutcome(.forceTwoFactor(currentUser))
            return true
        }
        guard SessionDecision.shouldInvalidateSession(httpError: error) else { return false }
        return await endSession(sentCookie: sentCookie, currentRoute: currentRoute)
    }

    /// `sentCookie` is what the socket was opened with, for the same reason as in `handleHTTPFailure`.
    @discardableResult
    public func handleWebSocketClose(code: Int, sentCookie: String?, currentRoute: String? = nil) async -> Bool {
        guard SessionDecision.shouldInvalidateSession(webSocketCloseCode: code) else { return false }
        return await endSession(sentCookie: sentCookie, currentRoute: currentRoute)
    }

    /// Stores a refreshed cookie, unless the request belonged to a session that has been replaced or signed out since.
    public func applyResponseHeaders(_ headers: [String: String], sentCookie: String?) async {
        if await core.applySetCookie(from: headers, sentCookie: sentCookie) {
            storageWarning = await core.lastWarning
        }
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

    /// False when the answer belonged to a session that has been replaced.
    private func endSession(sentCookie: String?, currentRoute: String?) async -> Bool {
        switch await core.invalidate(sentCookie: sentCookie, currentRoute: currentRoute, closeAllSockets: closeAllSockets) {
        case .stale:
            return false
        case .noSession:
            // No cookie to lose (trusted network, or sign-in was just turned on): ask again who we are.
            await refresh()
            return true
        case .ended:
            break
        }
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
            let me = try await requireClient().me(cookie: cookie)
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
            if let apiClient { reportIfUnverified(error, from: apiClient) }
            applyTransition(SignInState(
                step: .credentials,
                errorMessage: "Signed in, but couldn't load your account."
            ))
        }
    }

    private func requireClient() throws -> APIClient {
        guard let apiClient else { throw VerifiedConnectionError.connectionClosed }
        return apiClient
    }

    /// `launchOutcome` is set last, so its observer sees the rest of the state already updated.
    private func applyLaunchOutcome(_ outcome: LaunchOutcome) async {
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
        launchOutcome = outcome
    }

    private func applyTransition(_ nextState: SignInState) {
        signInState = nextState
        if nextState.step == .signInOff {
            // Sign-in was turned off since we asked (409): the launch tree decides what that opens (AC-203).
            Task { await refresh() }
        }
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
}
