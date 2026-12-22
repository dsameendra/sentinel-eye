// U-57 M100 mutation-kill tests for ForcedTwoFactorCore.
//
// Targets surviving mutant:
// - M01 (ForcedTwoFactorCore.swift:76): dropping `me.authEnabled &&` in
//   `requiresForcedTwoFactor(me:)` must still be caught when `via` is
//   `"session"` or `"bypass"` and `limited` is `true`.

import Testing
@testable import SentinelCore

@Suite("Forced 2FA mutation kills (U-57)")
struct ForcedTwoFactorMutationTests {
    @Test("M01: authEnabled false never requires forced 2FA even for limited session or bypass")
    func authDisabledWithSessionAndBypassNeverForced() {
        let sessionMe = MeDTO(
            authEnabled: false,
            via: "session",
            role: "admin",
            limited: true,
            sessionId: "s1",
            user: nil
        )
        let bypassMe = MeDTO(
            authEnabled: false,
            via: "bypass",
            role: "admin",
            limited: true,
            sessionId: "s2",
            user: nil
        )
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: sessionMe) == false)
        #expect(ForcedTwoFactorCore.requiresForcedTwoFactor(me: bypassMe) == false)
    }
}
