// Forced two-factor setup modal state machine and helpers (U-57, AC-206, F-010, P-008, B-013).
// Pure value types and reducer so every transition and guard is deterministically testable.
// Never log otpauth URIs, TOTP secrets, verification codes, or recovery codes.

import Foundation

public enum ForcedTwoFactorDismissAttempt: CaseIterable, Equatable, Sendable {
    case escape
    case closeCommand
    case scrimClick
    case sheetDrag
    case closeButton
}

public enum ForcedTwoFactorStep: Equatable, Sendable {
    case setup(otpauthURI: String, secret: String)
    case verify(otpauthURI: String, secret: String)
    case recoveryCodes([String])
    case complete
    case signedOut
}

public enum ForcedTwoFactorEvent: Equatable, Sendable {
    case dismissAttempt(ForcedTwoFactorDismissAttempt)
    case signOut
    case advanceToVerify
    case backToSetup
    case submitCode(String)
    case verifySucceeded(recoveryCodes: [String])
    case verifyFailed(APIError)
    case acknowledgeRecoveryCodes
    case meRefetched(Result<MeDTO, APIError>)
}

public enum ForcedTwoFactorEffect: Equatable, Sendable {
    case none
    case verifyCode(String)
    case refetchMe
    case openShell(MeDTO)
    case signOutAndShowLogin
}

public struct ForcedTwoFactorState: Equatable, Sendable {
    public var step: ForcedTwoFactorStep
    public var errorMessage: String?
    public var isSubmitting: Bool
    public var hasAcknowledgedRecoveryCodes: Bool

    public init(
        step: ForcedTwoFactorStep,
        errorMessage: String? = nil,
        isSubmitting: Bool = false,
        hasAcknowledgedRecoveryCodes: Bool = false
    ) {
        self.step = step
        self.errorMessage = errorMessage
        self.isSubmitting = isSubmitting
        self.hasAcknowledgedRecoveryCodes = hasAcknowledgedRecoveryCodes
    }
}

public struct ForcedTwoFactorTransition: Equatable, Sendable {
    public let state: ForcedTwoFactorState
    public let effect: ForcedTwoFactorEffect

    public init(state: ForcedTwoFactorState, effect: ForcedTwoFactorEffect) {
        self.state = state
        self.effect = effect
    }
}

public enum ForcedTwoFactorCore: Sendable {
    private static let invalidCodeMessage = "Enter the 6-digit code from your authenticator app."

    public static func requiresForcedTwoFactor(me: MeDTO) -> Bool {
        me.authEnabled && me.limited && (me.via == "session" || me.via == "bypass")
    }

    public static func requiresForcedTwoFactor(error: APIError) -> Bool {
        error.requiresTwoFactorEnrolment
    }

    public static func isInteractiveDismissDisabled(step: ForcedTwoFactorStep) -> Bool {
        switch step {
        case .setup, .verify, .recoveryCodes:
            return true
        case .complete, .signedOut:
            return false
        }
    }

    public static func canDismiss(step: ForcedTwoFactorStep, attempt _: ForcedTwoFactorDismissAttempt) -> Bool {
        !isInteractiveDismissDisabled(step: step)
    }

    public static func validateVerificationCode(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count == 6,
              trimmed.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        else {
            return invalidCodeMessage
        }
        return nil
    }

    public static func formatSecretInGroups(_ secret: String) -> String {
        let chars = Array(secret.uppercased().filter { !$0.isWhitespace })
        guard !chars.isEmpty else { return "" }
        return stride(from: 0, to: chars.count, by: 4).map { start in
            let end = min(start + 4, chars.count)
            return String(chars[start..<end])
        }.joined(separator: " ")
    }

    public static func formatRecoveryCodesForExport(_ codes: [String]) -> String {
        guard !codes.isEmpty else { return "" }
        return codes.joined(separator: "\n") + "\n"
    }

    public static func reduce(
        state: ForcedTwoFactorState,
        event: ForcedTwoFactorEvent
    ) -> ForcedTwoFactorTransition {
        guard isInteractiveDismissDisabled(step: state.step) else {
            return ForcedTwoFactorTransition(state: state, effect: .none)
        }

        switch event {
        case .dismissAttempt:
            return ForcedTwoFactorTransition(state: state, effect: .none)

        case .signOut:
            return ForcedTwoFactorTransition(
                state: ForcedTwoFactorState(
                    step: .signedOut,
                    errorMessage: nil,
                    isSubmitting: false,
                    hasAcknowledgedRecoveryCodes: false
                ),
                effect: .signOutAndShowLogin
            )

        case .advanceToVerify:
            guard case let .setup(otpauthURI, secret) = state.step else {
                return ForcedTwoFactorTransition(state: state, effect: .none)
            }
            return ForcedTwoFactorTransition(
                state: ForcedTwoFactorState(step: .verify(otpauthURI: otpauthURI, secret: secret)),
                effect: .none
            )

        case .backToSetup:
            guard case let .verify(otpauthURI, secret) = state.step else {
                return ForcedTwoFactorTransition(state: state, effect: .none)
            }
            return ForcedTwoFactorTransition(
                state: ForcedTwoFactorState(step: .setup(otpauthURI: otpauthURI, secret: secret)),
                effect: .none
            )

        case let .submitCode(rawCode):
            guard case .verify = state.step, !state.isSubmitting else {
                return ForcedTwoFactorTransition(state: state, effect: .none)
            }
            if let validationError = validateVerificationCode(rawCode) {
                var next = state
                next.errorMessage = validationError
                next.isSubmitting = false
                return ForcedTwoFactorTransition(state: next, effect: .none)
            }
            let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
            var next = state
            next.errorMessage = nil
            next.isSubmitting = true
            return ForcedTwoFactorTransition(state: next, effect: .verifyCode(trimmed))

        case let .verifySucceeded(recoveryCodes):
            guard case .verify = state.step else {
                return ForcedTwoFactorTransition(state: state, effect: .none)
            }
            return ForcedTwoFactorTransition(
                state: ForcedTwoFactorState(
                    step: .recoveryCodes(recoveryCodes),
                    errorMessage: nil,
                    isSubmitting: false,
                    hasAcknowledgedRecoveryCodes: false
                ),
                effect: .none
            )

        case let .verifyFailed(error):
            guard case .verify = state.step else {
                return ForcedTwoFactorTransition(state: state, effect: .none)
            }
            var next = state
            next.isSubmitting = false
            next.errorMessage = mapVerifyError(error)
            return ForcedTwoFactorTransition(state: next, effect: .none)

        case .acknowledgeRecoveryCodes:
            guard case .recoveryCodes = state.step, !state.isSubmitting else {
                return ForcedTwoFactorTransition(state: state, effect: .none)
            }
            var next = state
            next.isSubmitting = true
            next.hasAcknowledgedRecoveryCodes = true
            next.errorMessage = nil
            return ForcedTwoFactorTransition(state: next, effect: .refetchMe)

        case let .meRefetched(result):
            guard case .recoveryCodes = state.step else {
                return ForcedTwoFactorTransition(state: state, effect: .none)
            }
            return reduceMeRefetched(state: state, result: result)
        }
    }

    private static func mapVerifyError(_ error: APIError) -> String {
        switch error {
        case .unauthorized:
            return "That code isn't right"
        case let .rateLimited(retryAfter, detail):
            if let seconds = retryAfter, seconds > 0 {
                return "Too many attempts; try again in \(seconds) s"
            }
            if !detail.isEmpty {
                return detail
            }
            return "Too many attempts; try again shortly."
        case .httpError(status: 409, code: _, detail: _):
            return "Sign-in is off"
        default:
            return error.detail
        }
    }

    private static func reduceMeRefetched(
        state: ForcedTwoFactorState,
        result: Result<MeDTO, APIError>
    ) -> ForcedTwoFactorTransition {
        switch result {
        case let .success(me):
            if !me.authEnabled || (!me.limited && (me.via == "session" || me.via == "bypass")) {
                return ForcedTwoFactorTransition(
                    state: ForcedTwoFactorState(
                        step: .complete,
                        errorMessage: nil,
                        isSubmitting: false,
                        hasAcknowledgedRecoveryCodes: true
                    ),
                    effect: .openShell(me)
                )
            }
            if me.via == "anon" {
                return ForcedTwoFactorTransition(
                    state: ForcedTwoFactorState(
                        step: .signedOut,
                        errorMessage: nil,
                        isSubmitting: false,
                        hasAcknowledgedRecoveryCodes: false
                    ),
                    effect: .signOutAndShowLogin
                )
            }
            var next = state
            next.isSubmitting = false
            next.hasAcknowledgedRecoveryCodes = false
            next.errorMessage = me.limited
                ? "Two-factor authentication is still required."
                : "Could not verify your session. Please try again or sign out."
            return ForcedTwoFactorTransition(state: next, effect: .none)

        case let .failure(error):
            if case .unauthorized = error {
                return ForcedTwoFactorTransition(
                    state: ForcedTwoFactorState(
                        step: .signedOut,
                        errorMessage: nil,
                        isSubmitting: false,
                        hasAcknowledgedRecoveryCodes: false
                    ),
                    effect: .signOutAndShowLogin
                )
            }
            var next = state
            next.isSubmitting = false
            next.hasAcknowledgedRecoveryCodes = false
            next.errorMessage = error.detail
            return ForcedTwoFactorTransition(state: next, effect: .none)
        }
    }
}
