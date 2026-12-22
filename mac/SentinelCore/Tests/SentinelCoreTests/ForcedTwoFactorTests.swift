// U-57 / AC-206 / F-010 / P-008 / B-013:
// Fail-first tests for the forced two-factor setup modal core logic (100% M100).
//
// Exact public Swift API contract expected in SentinelCore
// (mac/SentinelCore/Sources/SentinelCore/Account/ForcedTwoFactorCore.swift):
//
//   public enum ForcedTwoFactorDismissAttempt: CaseIterable, Equatable, Sendable {
//       case escape
//       case closeCommand       // Cmd-W
//       case scrimClick
//       case sheetDrag          // interactive sheet dismissal
//       case closeButton
//   }
//
//   public enum ForcedTwoFactorStep: Equatable, Sendable {
//       case setup(otpauthURI: String, secret: String)
//       case verify(otpauthURI: String, secret: String)
//       case recoveryCodes([String])
//       case complete
//       case signedOut
//   }
//
//   public enum ForcedTwoFactorEvent: Equatable, Sendable {
//       case dismissAttempt(ForcedTwoFactorDismissAttempt)
//       case signOut
//       case advanceToVerify
//       case backToSetup
//       case submitCode(String)
//       case verifySucceeded(recoveryCodes: [String])
//       case verifyFailed(APIError)
//       case acknowledgeRecoveryCodes
//       case meRefetched(Result<MeDTO, APIError>)
//   }
//
//   public enum ForcedTwoFactorEffect: Equatable, Sendable {
//       case none
//       case verifyCode(String)
//       case refetchMe
//       case openShell(MeDTO)
//       case signOutAndShowLogin
//   }
//
//   public struct ForcedTwoFactorState: Equatable, Sendable {
//       public var step: ForcedTwoFactorStep
//       public var errorMessage: String?
//       public var isSubmitting: Bool
//       public var hasAcknowledgedRecoveryCodes: Bool
//       public init(
//           step: ForcedTwoFactorStep,
//           errorMessage: String? = nil,
//           isSubmitting: Bool = false,
//           hasAcknowledgedRecoveryCodes: Bool = false
//       )
//   }
//
//   public struct ForcedTwoFactorTransition: Equatable, Sendable {
//       public let state: ForcedTwoFactorState
//       public let effect: ForcedTwoFactorEffect
//       public init(state: ForcedTwoFactorState, effect: ForcedTwoFactorEffect)
//   }
//
//   public enum ForcedTwoFactorCore {
//       public static func requiresForcedTwoFactor(me: MeDTO) -> Bool
//       public static func requiresForcedTwoFactor(error: APIError) -> Bool
//       public static func canDismiss(step: ForcedTwoFactorStep, attempt: ForcedTwoFactorDismissAttempt) -> Bool
//       public static func isInteractiveDismissDisabled(step: ForcedTwoFactorStep) -> Bool
//       public static func validateVerificationCode(_ input: String) -> String?
//       public static func formatSecretInGroups(_ secret: String) -> String
//       public static func formatRecoveryCodesForExport(_ codes: [String]) -> String
//       public static func reduce(
//           state: ForcedTwoFactorState,
//           event: ForcedTwoFactorEvent
//       ) -> ForcedTwoFactorTransition
//   }

import Foundation
import Testing
@testable import SentinelCore

private func makeMe(
    authEnabled: Bool,
    via: String,
    role: String? = "admin",
    limited: Bool = false,
    sessionId: String? = "s1",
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

private let sampleURI = "otpauth://totp/SentinelEye:admin?secret=JBSWY3DPEHPK3PXP&issuer=SentinelEye"
private let sampleSecret = "JBSWY3DPEHPK3PXP"
private let sampleCodes = ["ab12-cd34", "ef56-gh78", "ij90-kl12"]

// MARK: - Limited decision (AC-206, F-010, P-008)

@Suite("Forced 2FA limited decision (AC-206, P-008)")
struct ForcedTwoFactorLimitedDecisionTests {
    @Test("limited session via session or bypass requires forced 2FA")
    func limitedSessionAndBypass() {
        let sessionMe = makeMe(authEnabled: true, via: "session", role: "admin", limited: true)
        let bypassMe = makeMe(authEnabled: true, via: "bypass", role: "admin", limited: true)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: sessionMe) == true)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: bypassMe) == true)
    }

    @Test("non-limited session or bypass does not require forced 2FA")
    func nonLimitedSessionAndBypass() {
        let sessionMe = makeMe(authEnabled: true, via: "session", role: "admin", limited: false)
        let bypassMe = makeMe(authEnabled: true, via: "bypass", role: "viewer", limited: false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: sessionMe) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: bypassMe) == false)
    }

    @Test("auth disabled never requires forced 2FA even if limited is true")
    func authDisabledNeverForced() {
        let me = makeMe(authEnabled: false, via: "none", role: "admin", limited: true)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: me) == false)
    }

    @Test("anonymous or unknown via never opens forced 2FA modal before sign-in")
    func anonAndUnknownVia() {
        let anon = makeMe(authEnabled: true, via: "anon", role: nil, limited: true)
        let unknown = makeMe(authEnabled: true, via: "unexpected", role: "admin", limited: true)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: anon) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: unknown) == false)
    }

    @Test("only HTTP 403 with code 2fa_required re-opens forced 2FA")
    func apiErrorTrigger() {
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(error: .forbidden(code: "2fa_required", detail: "Enrol 2FA")) == true)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(error: .forbidden(code: "forbidden", detail: "Denied")) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(error: .forbidden(code: nil, detail: "2fa_required")) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(error: .unauthorized(code: "auth_required", detail: "Sign in")) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(error: .notFound(detail: "Missing")) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(error: .rateLimited(retryAfter: 5, detail: "Slow")) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(error: .serverError(status: 500, detail: "Boom")) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(error: .decodingError("bad")) == false)
    }
}

// MARK: - Non-dismissible guard (AC-206, F-010, B-013)

@Suite("Forced 2FA non-dismissible guard (AC-206, B-013)")
struct ForcedTwoFactorDismissGuardTests {
    @Test("all dismiss attempts are ignored in setup, verify, and recoveryCodes steps")
    func allDismissAttemptsIgnoredWhileActive() {
        let activeSteps: [ForcedTwoFactorStep] = [
            .setup(otpauthURI: sampleURI, secret: sampleSecret),
            .verify(otpauthURI: sampleURI, secret: sampleSecret),
            .recoveryCodes(sampleCodes),
        ]

        for step in activeSteps {
            #expect(ForcedTwoFactorCore.isInteractiveDismissDisabled(step: step) == true)
            for attempt in ForcedTwoFactorDismissAttempt.allCases {
                #expect(ForcedTwoFactorCore.canDismiss(step: step, attempt: attempt) == false)

                let state = ForcedTwoFactorState(step: step, errorMessage: "keep-me", isSubmitting: false)
                let transition = ForcedTwoFactorCore.reduce(state: state, event: .dismissAttempt(attempt))
                #expect(transition.state == state)
                #expect(transition.effect == .none)
            }
        }
    }

    @Test("terminal steps allow dismissal and re-enable interactive dismiss")
    func terminalStepsAllowDismissal() {
        for step in [ForcedTwoFactorStep.complete, .signedOut] {
            #expect(ForcedTwoFactorCore.isInteractiveDismissDisabled(step: step) == false)
            for attempt in ForcedTwoFactorDismissAttempt.allCases {
                #expect(ForcedTwoFactorCore.canDismiss(step: step, attempt: attempt) == true)
            }
        }
    }

    @Test("signOut exits modal from every active step including recoveryCodes")
    func signOutExitsEveryActiveStep() {
        let activeSteps: [ForcedTwoFactorStep] = [
            .setup(otpauthURI: sampleURI, secret: sampleSecret),
            .verify(otpauthURI: sampleURI, secret: sampleSecret),
            .recoveryCodes(sampleCodes),
        ]

        for step in activeSteps {
            let state = ForcedTwoFactorState(step: step, errorMessage: "err", isSubmitting: true)
            let transition = ForcedTwoFactorCore.reduce(state: state, event: .signOut)
            #expect(transition.state.step == .signedOut)
            #expect(transition.state.errorMessage == nil)
            #expect(transition.state.isSubmitting == false)
            #expect(transition.effect == .signOutAndShowLogin)
        }
    }
}

// MARK: - Formatting & validation helpers (S3, F-010)

@Suite("Forced 2FA code validation and formatting")
struct ForcedTwoFactorHelpersTests {
    @Test("validateVerificationCode accepts exact 6 ASCII digits with surrounding whitespace")
    func codeValidation() {
        #expect(ForcedTwoFactorCore.validateVerificationCode("123456") == nil)
        #expect(ForcedTwoFactorCore.validateVerificationCode("  004912 \n") == nil)

        let expectedError = "Enter the 6-digit code from your authenticator app."
        #expect(ForcedTwoFactorCore.validateVerificationCode("") == expectedError)
        #expect(ForcedTwoFactorCore.validateVerificationCode("   ") == expectedError)
        #expect(ForcedTwoFactorCore.validateVerificationCode("12345") == expectedError)
        #expect(ForcedTwoFactorCore.validateVerificationCode("1234567") == expectedError)
        #expect(ForcedTwoFactorCore.validateVerificationCode("12345a") == expectedError)
        #expect(ForcedTwoFactorCore.validateVerificationCode("12 456") == expectedError)
    }

    @Test("formatSecretInGroups uppercases and groups into blocks of 4")
    func secretGrouping() {
        #expect(ForcedTwoFactorCore.formatSecretInGroups("jbswy3dpehpk3pxp") == "JBSW Y3DP EHPK 3PXP")
        #expect(ForcedTwoFactorCore.formatSecretInGroups("abcd efgh ij") == "ABCD EFGH IJ")
        #expect(ForcedTwoFactorCore.formatSecretInGroups("   ") == "")
        #expect(ForcedTwoFactorCore.formatSecretInGroups("ab") == "AB")
    }

    @Test("formatRecoveryCodesForExport formats newline-delimited text with trailing newline")
    func recoveryExportFormatting() {
        #expect(ForcedTwoFactorCore.formatRecoveryCodesForExport([]) == "")
        #expect(ForcedTwoFactorCore.formatRecoveryCodesForExport(sampleCodes) == "ab12-cd34\nef56-gh78\nij90-kl12\n")
    }
}

// MARK: - Step transitions & error mapping (AC-206, B-013)

@Suite("Forced 2FA step transitions and error mapping")
struct ForcedTwoFactorTransitionTests {
    @Test("setup advances to verify and verify can go back to setup")
    func setupAndVerifyNavigation() {
        let initial = ForcedTwoFactorState(step: .setup(otpauthURI: sampleURI, secret: sampleSecret), errorMessage: "old")
        let advanced = ForcedTwoFactorCore.reduce(state: initial, event: .advanceToVerify)
        #expect(advanced.state.step == .verify(otpauthURI: sampleURI, secret: sampleSecret))
        #expect(advanced.state.errorMessage == nil)
        #expect(advanced.effect == .none)

        let back = ForcedTwoFactorCore.reduce(
            state: ForcedTwoFactorState(step: advanced.state.step, errorMessage: "err"),
            event: .backToSetup
        )
        #expect(back.state.step == .setup(otpauthURI: sampleURI, secret: sampleSecret))
        #expect(back.state.errorMessage == nil)
        #expect(back.effect == .none)

        // Wrong-step navigation is ignored
        #expect(ForcedTwoFactorCore.reduce(state: initial, event: .backToSetup) == .init(state: initial, effect: .none))
        #expect(ForcedTwoFactorCore.reduce(state: advanced.state, event: .advanceToVerify) == .init(state: advanced.state, effect: .none))
    }

    @Test("submitCode validates locally, trims valid code, and prevents duplicate submission")
    func submitCodeFlow() {
        let verifyState = ForcedTwoFactorState(step: .verify(otpauthURI: sampleURI, secret: sampleSecret))

        let invalid = ForcedTwoFactorCore.reduce(state: verifyState, event: .submitCode("123"))
        #expect(invalid.state.step == verifyState.step)
        #expect(invalid.state.isSubmitting == false)
        #expect(invalid.state.errorMessage == "Enter the 6-digit code from your authenticator app.")
        #expect(invalid.effect == .none)

        let valid = ForcedTwoFactorCore.reduce(state: verifyState, event: .submitCode(" 654321 "))
        #expect(valid.state.step == verifyState.step)
        #expect(valid.state.isSubmitting == true)
        #expect(valid.state.errorMessage == nil)
        #expect(valid.effect == .verifyCode("654321"))

        // Duplicate submit while in flight is ignored
        let duplicate = ForcedTwoFactorCore.reduce(state: valid.state, event: .submitCode("111111"))
        #expect(duplicate.state == valid.state)
        #expect(duplicate.effect == .none)

        // submitCode outside .verify is ignored
        let setupState = ForcedTwoFactorState(step: .setup(otpauthURI: sampleURI, secret: sampleSecret))
        #expect(ForcedTwoFactorCore.reduce(state: setupState, event: .submitCode("654321")) == .init(state: setupState, effect: .none))
    }

    @Test("verifySucceeded enters non-dismissible recoveryCodes step")
    func verifySucceededEntersRecoveryCodes() {
        let state = ForcedTwoFactorState(
            step: .verify(otpauthURI: sampleURI, secret: sampleSecret),
            errorMessage: "old",
            isSubmitting: true
        )
        let transition = ForcedTwoFactorCore.reduce(state: state, event: .verifySucceeded(recoveryCodes: sampleCodes))
        #expect(transition.state.step == .recoveryCodes(sampleCodes))
        #expect(transition.state.errorMessage == nil)
        #expect(transition.state.isSubmitting == false)
        #expect(transition.state.hasAcknowledgedRecoveryCodes == false)
        #expect(transition.effect == .none)

        // Recovery step remains non-dismissible (B-013)
        #expect(ForcedTwoFactorCore.isInteractiveDismissDisabled(step: transition.state.step) == true)
        #expect(ForcedTwoFactorCore.canDismiss(step: transition.state.step, attempt: .escape) == false)

        // Ignored outside .verify
        let setupState = ForcedTwoFactorState(step: .setup(otpauthURI: sampleURI, secret: sampleSecret))
        #expect(ForcedTwoFactorCore.reduce(state: setupState, event: .verifySucceeded(recoveryCodes: sampleCodes)) == .init(state: setupState, effect: .none))
    }

    @Test("verifyFailed maps 401, 429, 409, and generic API errors without leaving verify")
    func verifyErrorMapping() {
        let base = ForcedTwoFactorState(
            step: .verify(otpauthURI: sampleURI, secret: sampleSecret),
            isSubmitting: true
        )

        let unauth = ForcedTwoFactorCore.reduce(
            state: base,
            event: .verifyFailed(.unauthorized(code: nil, detail: "bad"))
        )
        #expect(unauth.state.step == base.step)
        #expect(unauth.state.isSubmitting == false)
        #expect(unauth.state.errorMessage == "That code isn't right")
        #expect(unauth.effect == .none)

        let rateWithHeader = ForcedTwoFactorCore.reduce(
            state: base,
            event: .verifyFailed(.rateLimited(retryAfter: 15, detail: "slow"))
        )
        #expect(rateWithHeader.state.isSubmitting == false)
        #expect(rateWithHeader.state.errorMessage == "Too many attempts; try again in 15 s")

        let rateNoHeader = ForcedTwoFactorCore.reduce(
            state: base,
            event: .verifyFailed(.rateLimited(retryAfter: nil, detail: "Too many codes"))
        )
        #expect(rateNoHeader.state.errorMessage == "Too many codes")

        let rateEmptyDetail = ForcedTwoFactorCore.reduce(
            state: base,
            event: .verifyFailed(.rateLimited(retryAfter: 0, detail: ""))
        )
        #expect(rateEmptyDetail.state.errorMessage == "Too many attempts; try again shortly.")

        let conflict = ForcedTwoFactorCore.reduce(
            state: base,
            event: .verifyFailed(.httpError(status: 409, code: nil, detail: "off"))
        )
        #expect(conflict.state.errorMessage == "Sign-in is off")

        let server = ForcedTwoFactorCore.reduce(
            state: base,
            event: .verifyFailed(.serverError(status: 500, detail: "Backend error"))
        )
        #expect(server.state.errorMessage == "Backend error")

        // Ignored outside .verify
        let setupState = ForcedTwoFactorState(step: .setup(otpauthURI: sampleURI, secret: sampleSecret))
        let ignored = ForcedTwoFactorCore.reduce(state: setupState, event: .verifyFailed(.serverError(status: 500, detail: "x")))
        #expect(ignored == .init(state: setupState, effect: .none))
    }

    @Test("acknowledgeRecoveryCodes triggers me refetch and blocks duplicates")
    func acknowledgeAndRefetch() {
        let recState = ForcedTwoFactorState(step: .recoveryCodes(sampleCodes))
        let ack = ForcedTwoFactorCore.reduce(state: recState, event: .acknowledgeRecoveryCodes)
        #expect(ack.state.step == .recoveryCodes(sampleCodes))
        #expect(ack.state.isSubmitting == true)
        #expect(ack.state.hasAcknowledgedRecoveryCodes == true)
        #expect(ack.state.errorMessage == nil)
        #expect(ack.effect == .refetchMe)

        // Duplicate ack while refetch is in flight is ignored
        let dup = ForcedTwoFactorCore.reduce(state: ack.state, event: .acknowledgeRecoveryCodes)
        #expect(dup == .init(state: ack.state, effect: .none))

        // Ignored outside .recoveryCodes
        let setupState = ForcedTwoFactorState(step: .setup(otpauthURI: sampleURI, secret: sampleSecret))
        #expect(ForcedTwoFactorCore.reduce(state: setupState, event: .acknowledgeRecoveryCodes) == .init(state: setupState, effect: .none))
    }

    @Test("meRefetched unlocks only when no longer limited; stays locked if still limited")
    func meRefetchedOutcomes() {
        let recState = ForcedTwoFactorState(
            step: .recoveryCodes(sampleCodes),
            isSubmitting: true,
            hasAcknowledgedRecoveryCodes: true
        )

        // Unlocked session opens shell
        let unlocked = makeMe(authEnabled: true, via: "session", role: "admin", limited: false)
        let ok = ForcedTwoFactorCore.reduce(state: recState, event: .meRefetched(.success(unlocked)))
        #expect(ok.state.step == .complete)
        #expect(ok.state.isSubmitting == false)
        #expect(ok.state.errorMessage == nil)
        #expect(ok.state.hasAcknowledgedRecoveryCodes == true)
        #expect(ok.effect == .openShell(unlocked))

        // Unlocked bypass opens shell
        let unlockedBypass = makeMe(authEnabled: true, via: "bypass", role: "admin", limited: false)
        let okBypass = ForcedTwoFactorCore.reduce(state: recState, event: .meRefetched(.success(unlockedBypass)))
        #expect(okBypass.state.step == .complete)
        #expect(okBypass.effect == .openShell(unlockedBypass))

        // Sign-in turned off opens shell
        let signInOff = makeMe(authEnabled: false, via: "none", role: "admin", limited: false)
        let okOff = ForcedTwoFactorCore.reduce(state: recState, event: .meRefetched(.success(signInOff)))
        #expect(okOff.state.step == .complete)
        #expect(okOff.effect == .openShell(signInOff))

        // Still limited refuses to unlock
        let stillLimited = makeMe(authEnabled: true, via: "session", role: "admin", limited: true)
        let blocked = ForcedTwoFactorCore.reduce(state: recState, event: .meRefetched(.success(stillLimited)))
        #expect(blocked.state.step == .recoveryCodes(sampleCodes))
        #expect(blocked.state.isSubmitting == false)
        #expect(blocked.state.hasAcknowledgedRecoveryCodes == false)
        #expect(blocked.state.errorMessage == "Two-factor authentication is still required.")
        #expect(blocked.effect == .none)

        // Anon redirects to sign-in
        let anon = makeMe(authEnabled: true, via: "anon", role: nil, limited: false)
        let toSignIn = ForcedTwoFactorCore.reduce(state: recState, event: .meRefetched(.success(anon)))
        #expect(toSignIn.state.step == .signedOut)
        #expect(toSignIn.effect == .signOutAndShowLogin)

        // Unexpected via fails closed inside recoveryCodes
        let unexpected = makeMe(authEnabled: true, via: "mystery", role: "admin", limited: false)
        let failClosed = ForcedTwoFactorCore.reduce(state: recState, event: .meRefetched(.success(unexpected)))
        #expect(failClosed.state.step == .recoveryCodes(sampleCodes))
        #expect(failClosed.state.isSubmitting == false)
        #expect(failClosed.state.hasAcknowledgedRecoveryCodes == false)
        #expect(failClosed.state.errorMessage == "Could not verify your session. Please try again or sign out.")
        #expect(failClosed.effect == .none)

        // 401 failure signs out
        let unauth = ForcedTwoFactorCore.reduce(
            state: recState,
            event: .meRefetched(.failure(.unauthorized(code: "auth_required", detail: "expired")))
        )
        #expect(unauth.state.step == .signedOut)
        #expect(unauth.state.isSubmitting == false)
        #expect(unauth.effect == .signOutAndShowLogin)

        // Other failure stays in recoveryCodes with detail
        let err = ForcedTwoFactorCore.reduce(
            state: recState,
            event: .meRefetched(.failure(.serverError(status: 503, detail: "Unavailable")))
        )
        #expect(err.state.step == .recoveryCodes(sampleCodes))
        #expect(err.state.isSubmitting == false)
        #expect(err.state.hasAcknowledgedRecoveryCodes == false)
        #expect(err.state.errorMessage == "Unavailable")
        #expect(err.effect == .none)

        // Ignored outside .recoveryCodes
        let setupState = ForcedTwoFactorState(step: .setup(otpauthURI: sampleURI, secret: sampleSecret))
        #expect(ForcedTwoFactorCore.reduce(state: setupState, event: .meRefetched(.success(unlocked))) == .init(state: setupState, effect: .none))
    }

    @Test("terminal steps ignore all subsequent events")
    func terminalStepsIgnoreEvents() {
        let events: [ForcedTwoFactorEvent] = [
            .dismissAttempt(.escape),
            .signOut,
            .advanceToVerify,
            .backToSetup,
            .submitCode("123456"),
            .verifySucceeded(recoveryCodes: sampleCodes),
            .verifyFailed(.serverError(status: 500, detail: "x")),
            .acknowledgeRecoveryCodes,
            .meRefetched(.success(makeMe(authEnabled: true, via: "session", limited: false))),
        ]

        for step in [ForcedTwoFactorStep.complete, .signedOut] {
            let state = ForcedTwoFactorState(step: step)
            for event in events {
                let result = ForcedTwoFactorCore.reduce(state: state, event: event)
                #expect(result.state == state)
                #expect(result.effect == .none)
            }
        }
    }
}
