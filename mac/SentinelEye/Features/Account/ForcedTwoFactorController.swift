// Drives the forced two-factor screen: fetches the setup key, sends the code, and hands the refreshed account back to
// the session. Decisions stay in ForcedTwoFactorCore. Never log the key, codes or recovery codes held here.

import Foundation
import Observation
import SentinelCore
import SwiftUI

@MainActor
@Observable
final class ForcedTwoFactorController {
    /// Nil until the backend has issued a setup key.
    private(set) var state: ForcedTwoFactorState?
    private(set) var setupError: String?

    @ObservationIgnored private let context: AppContext

    init(context: AppContext) {
        self.context = context
    }

    var isShowingRecoveryCodes: Bool {
        if case .recoveryCodes = state?.step { return true }
        return false
    }

    func begin() async {
        setupError = nil
        do {
            let setup = try await context.decode(TotpSetup.self, from: .authTotpBegin)
            state = ForcedTwoFactorState(step: .setup(otpauthURI: setup.uri, secret: setup.secret))
        } catch {
            setupError = Self.apiError(error).detail
        }
    }

    func handle(_ event: ForcedTwoFactorEvent) {
        guard let current = state else { return }
        let transition = ForcedTwoFactorCore.reduce(state: current, event: event)
        state = transition.state
        switch transition.effect {
        case .none:
            break
        case let .verifyCode(code):
            Task { await verify(code) }
        case .refetchMe:
            Task { await refetchMe() }
        case let .openShell(me):
            Task { await context.session.adopt(me) }
        case .signOutAndShowLogin:
            signOut()
        }
    }

    func signOut() {
        Task { await context.session.signOut() }
    }

    private func verify(_ code: String) async {
        do {
            let body = try JSONEncoder().encode(["code": code])
            let answer = try await context.decode(
                TotpConfirmation.self,
                from: .authTotpConfirm,
                headers: ["Content-Type": "application/json"],
                body: body
            )
            handle(.verifySucceeded(recoveryCodes: answer.recoveryCodes))
        } catch {
            handle(.verifyFailed(Self.apiError(error)))
        }
    }

    private func refetchMe() async {
        do {
            handle(.meRefetched(.success(try await context.decode(MeDTO.self, from: .authMe))))
        } catch {
            handle(.meRefetched(.failure(Self.apiError(error))))
        }
    }

    private static func apiError(_ error: any Error) -> APIError {
        (error as? APIError) ?? .httpError(status: 0, code: nil, detail: "Couldn't reach the video engine. Try again.")
    }
}

/// `POST /api/auth/totp/begin`
private struct TotpSetup: Decodable {
    let secret: String
    let uri: String
}

/// `POST /api/auth/totp/confirm`
private struct TotpConfirmation: Decodable {
    let recoveryCodes: [String]

    enum CodingKeys: String, CodingKey {
        case recoveryCodes = "recovery_codes"
    }
}

struct ForcedTwoFactorScreen: View {
    let controller: ForcedTwoFactorController

    var body: some View {
        if let state = controller.state {
            ForcedTwoFactorModalView(state: state, onEvent: controller.handle)
        } else if let error = controller.setupError {
            LaunchFailureView(
                title: "Can't set up two-factor authentication",
                message: error,
                quitTitle: "Sign out",
                onRetry: { Task { await controller.begin() } },
                onQuit: controller.signOut
            )
        } else {
            ProgressView()
                .accessibilityLabel("Preparing two-factor setup")
        }
    }
}
