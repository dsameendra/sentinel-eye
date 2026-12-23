// U-INT: launch-phase state machine that ties instance guard, Supervisor, session and reset sign-in together
// (AC-020, AC-103, AC-104, AC-107..AC-109, AC-202, AC-206, AC-217, AC-233).

import Foundation
@testable import SentinelCore
import Testing

private func me(_ via: String = "session", role: String = "admin", limited: Bool = false, auth: Bool = true) -> MeDTO {
    MeDTO(authEnabled: auth, via: via, role: role, limited: limited)
}

private let finding = ForeignBackendFinding(port: 8007, kind: .backendStatus)
private let typed = StartAnywayPolicy.allowedWithTypedConfirmation(requiredPhrase: "LOCK MY RECORDER")

/// A flow that has started its engine on `port` and is waiting for the session answer.
private func connected(port: UInt16 = 50001) -> LaunchFlow {
    var flow = LaunchFlow()
    _ = flow.handle(.begin)
    _ = flow.handle(.preflightPassed)
    _ = flow.handle(.engine(.starting(port: port, elapsed: 0), logTail: ""))
    _ = flow.handle(.engine(.healthy(port: port, spawnedPID: 42), logTail: ""))
    return flow
}

private func inShell(_ user: MeDTO = me()) -> LaunchFlow {
    var flow = connected()
    _ = flow.handle(.session(.shellAuthenticated(user), generation: flow.generation))
    return flow
}

@Suite("Launch flow: before the engine")
struct LaunchFlowPreflightTests {
    @Test func beginRunsPreflightAndNothingElse() {
        var flow = LaunchFlow()
        #expect(flow.handle(.begin) == [.runPreflight])
        #expect(flow.screen == .starting(.checking))
    }

    @Test func beginTwiceDoesNotRestart() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        #expect(flow.handle(.begin).isEmpty)
    }

    @Test func cleanPreflightStartsEngine() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        #expect(flow.handle(.preflightPassed) == [.startEngine])
        #expect(flow.screen == .starting(.engine))
    }

    @Test func foreignBackendBlocksAndStartsNothing() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        #expect(flow.handle(.foreignBackend([finding], typed)).isEmpty)
        #expect(flow.screen == .foreignBackend([finding], typed))
        #expect(flow.handle(.retry) == [.runPreflight])
        #expect(flow.screen == .starting(.checking))
    }

    @Test func startAnywayOnlyWorksFromTheSheet() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        #expect(flow.handle(.startAnywayConfirmed).isEmpty)
        _ = flow.handle(.foreignBackend([finding], typed))
        #expect(flow.handle(.startAnywayConfirmed) == [.startEngine])
        #expect(flow.screen == .starting(.engine))
    }

    @Test func secondInstanceStartsNothing() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        #expect(flow.handle(.alreadyRunning) == [.activateOtherInstance])
        #expect(flow.screen == .alreadyRunning)
    }

    @Test func missingBackendIsAnErrorWithRetry() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        #expect(flow.handle(.preflightFailed("The video engine is missing.")).isEmpty)
        #expect(flow.screen == .failed(LaunchFailure(title: LaunchFailure.cantStartTitle, message: "The video engine is missing.")))
        #expect(flow.handle(.retry) == [.runPreflight])
    }

    @Test func portInUseShowsHoldersAndRetryRechecks() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        _ = flow.handle(.preflightPassed)
        let holder = PortHolder(pid: 9, command: "nginx")
        #expect(flow.handle(.portInUse(18007, [holder])).isEmpty)
        #expect(flow.screen == .portInUse(18007, [holder]))
        #expect(flow.handle(.retry) == [.stopEngineForRetry])
        #expect(flow.handle(.engineStoppedForRetry) == [.runPreflight])
    }
}

@Suite("Launch flow: engine and handshake")
struct LaunchFlowEngineTests {
    @Test func healthyConnectsExactlyOnce() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        _ = flow.handle(.preflightPassed)
        let first = flow.handle(.engine(.healthy(port: 5, spawnedPID: 42), logTail: ""))
        #expect(first == [.connect(EngineEndpoint(port: 5, guardianPID: 42), generation: flow.generation)])
        #expect(flow.screen == .starting(.connecting))
        // The Supervisor republishes .healthy on every 1 s probe, with pid 0 once the guardian is reaped.
        #expect(flow.handle(.engine(.healthy(port: 5, spawnedPID: 42), logTail: "")).isEmpty)
        #expect(flow.handle(.engine(.healthy(port: 5, spawnedPID: 0), logTail: "")).isEmpty)
    }

    @Test func respawnOnTheSamePortConnectsAgain() {
        var flow = connected(port: 5)
        let old = flow.generation
        _ = flow.handle(.engine(.restarting(attempt: 1, delay: 1, reason: "x"), logTail: ""))
        let effects = flow.handle(.engine(.healthy(port: 5, spawnedPID: 43), logTail: ""))
        #expect(effects == [.connect(EngineEndpoint(port: 5, guardianPID: 43), generation: flow.generation)])
        #expect(flow.generation > old)
    }

    @Test func engineFailureShowsLogTail() {
        var flow = connected()
        _ = flow.handle(.engine(.failed(message: "It didn't respond.", logTail: "", waitingForRetry: true), logTail: "last line"))
        #expect(flow.screen == .failed(LaunchFailure(title: LaunchFailure.cantStartTitle, message: "It didn't respond.", logTail: "last line")))
        // The supervisor gave up on it, but its processes may still be dying.
        #expect(flow.handle(.retry) == [.stopEngineForRetry])
        #expect(flow.handle(.engineStoppedForRetry) == [.runPreflight])
    }

    @Test func restartKeepsShellContentUnderAnOverlay() {
        var flow = inShell()
        #expect(!flow.isRestarting)
        _ = flow.handle(.engine(.restarting(attempt: 1, delay: 1, reason: "x"), logTail: ""))
        #expect(flow.screen == .shell(me()))
        #expect(flow.isRestarting)
        _ = flow.handle(.engine(.starting(port: 6, elapsed: 0), logTail: ""))
        #expect(flow.isRestarting)
        _ = flow.handle(.engine(.healthy(port: 6, spawnedPID: 44), logTail: ""))
        #expect(!flow.isRestarting)
        #expect(flow.screen == .shell(me()))
    }

    @Test func firstStartIsNotARestart() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        _ = flow.handle(.preflightPassed)
        _ = flow.handle(.engine(.starting(port: 6, elapsed: 0), logTail: ""))
        #expect(!flow.isRestarting)
        #expect(flow.screen == .starting(.engine))
    }

    @Test func failedHandshakeIsReportedOnceAndNeverShowsARole() {
        var flow = connected(port: 7)
        let generation = flow.generation
        #expect(flow.handle(.handshakeFailed(generation: generation)) == [.reportSecurityFailure(port: 7)])
        #expect(flow.handle(.handshakeFailed(generation: generation)).isEmpty)
        #expect(flow.handle(.session(.shellSignInOff(me("none", auth: false)), generation: generation)).isEmpty)
        #expect(flow.screen == .starting(.engine))
        _ = flow.handle(.engine(.failed(message: "repeated", logTail: "", waitingForRetry: true), logTail: ""))
        guard case let .failed(failure) = flow.screen else { Issue.record("expected failure"); return }
        #expect(failure.title == "This isn't the Sentinel Eye video engine on port 7")
        // A retry is a clean slate: a later, unrelated failure must not be blamed on the refused port.
        _ = flow.handle(.retry)
        _ = flow.handle(.engineStoppedForRetry)
        _ = flow.handle(.preflightPassed)
        _ = flow.handle(.engine(.failed(message: "m", logTail: "", waitingForRetry: true), logTail: ""))
        #expect(flow.screen == .failed(LaunchFailure(title: LaunchFailure.cantStartTitle, message: "m")))
    }

    @Test func handshakeTitleDoesNotOutliveASuccessfulConnection() {
        var flow = connected(port: 7)
        _ = flow.handle(.handshakeFailed(generation: flow.generation))
        _ = flow.handle(.engine(.healthy(port: 8, spawnedPID: 1), logTail: ""))
        _ = flow.handle(.session(.shellAuthenticated(me()), generation: flow.generation))
        _ = flow.handle(.engine(.failed(message: "m", logTail: "", waitingForRetry: true), logTail: ""))
        #expect(flow.screen == .failed(LaunchFailure(title: LaunchFailure.cantStartTitle, message: "m")))
    }

    @Test func externalBackendHasNoSupervisorToReportTo() {
        var flow = LaunchFlow()
        _ = flow.handle(.begin)
        let effects = flow.handle(.externalBackend(port: 9))
        #expect(effects == [.connect(EngineEndpoint(port: 9, guardianPID: nil), generation: flow.generation)])
        #expect(flow.handle(.handshakeFailed(generation: flow.generation)).isEmpty)
        guard case let .failed(failure) = flow.screen else { Issue.record("expected failure"); return }
        #expect(failure.title == "This isn't the Sentinel Eye video engine on port 9")
        #expect(flow.handle(.retry) == [.runPreflight])
    }

    @Test func stoppingTheEngineLeavesAStartButton() {
        var flow = inShell()
        #expect(flow.handle(.stopEngineRequested) == [.stopEngine])
        _ = flow.handle(.engine(.stopped, logTail: ""))
        #expect(flow.screen == .engineStopped)
        #expect(flow.handle(.retry) == [.stopEngineForRetry])
        #expect(flow.handle(.engineStoppedForRetry) == [.runPreflight])
    }
}

@Suite("Launch flow: retry with an engine that may still run")
struct LaunchFlowRetryTests {
    private let healthy = LaunchEvent.engine(.healthy(port: 50001, spawnedPID: 42), logTail: "")

    private func rejected() -> LaunchFlow {
        var flow = connected()
        _ = flow.handle(.session(.backendRejectedApp, generation: flow.generation))
        return flow
    }

    @Test func theEngineIsGoneBeforeAnythingIsChecked() {
        var flow = rejected()
        #expect(flow.handle(.retry) == [.stopEngineForRetry])
        #expect(flow.screen == .starting(.checking))
        // Nothing may start a second backend on the data directory meanwhile.
        #expect(flow.handle(.preflightPassed).isEmpty)
        #expect(flow.handle(.retry).isEmpty)
        #expect(flow.handle(.engine(.stopped, logTail: "")).isEmpty)
        #expect(flow.screen == .starting(.checking))
        #expect(flow.handle(.engineStoppedForRetry) == [.runPreflight])
        #expect(flow.handle(.engineStoppedForRetry).isEmpty)
        #expect(flow.handle(.preflightPassed) == [.startEngine])
    }

    @Test func lateHealthyBeforeTheForeignBackendIsIgnored() {
        var flow = rejected()
        _ = flow.handle(.retry)
        #expect(flow.handle(healthy).isEmpty)
        _ = flow.handle(.engineStoppedForRetry)
        #expect(flow.handle(healthy).isEmpty)
        _ = flow.handle(.foreignBackend([finding], typed))
        #expect(flow.screen == .foreignBackend([finding], typed))
    }

    @Test func lateHealthyAfterTheForeignBackendIsIgnored() {
        var flow = rejected()
        _ = flow.handle(.retry)
        _ = flow.handle(.engineStoppedForRetry)
        _ = flow.handle(.foreignBackend([finding], typed))
        #expect(flow.handle(healthy).isEmpty)
        #expect(flow.handle(.engine(.restarting(attempt: 1, delay: 1, reason: "x"), logTail: "")).isEmpty)
        #expect(flow.screen == .foreignBackend([finding], typed))
    }

    @Test func aLatePortFailureDoesNotReplaceTheCheck() {
        var flow = rejected()
        _ = flow.handle(.retry)
        _ = flow.handle(.portInUse(18007, []))
        #expect(flow.screen == .starting(.checking))
    }
}

@Suite("Launch flow: an owner that can't be confirmed")
struct LaunchFlowUnconfirmedTests {
    @Test func itIsRefusedWithoutCountingAsAnAttack() {
        var flow = inShell()
        #expect(flow.handle(.ownerUnconfirmed(generation: flow.generation)) == [.closeShell])
        guard case .failed = flow.screen else { Issue.record("expected failure"); return }
        // Another user's listener stays invisible on this port, so trying again must pick a new one.
        #expect(flow.handle(.retry) == [.stopEngineForRetry])
    }

    @Test func aRestartingEngineReplacesTheCard() {
        var flow = connected()
        _ = flow.handle(.ownerUnconfirmed(generation: flow.generation))
        _ = flow.handle(.engine(.restarting(attempt: 1, delay: 1, reason: "x"), logTail: ""))
        #expect(flow.screen == .starting(.engine))
    }

    @Test func aStaleReportIsIgnored() {
        var flow = connected()
        #expect(flow.handle(.ownerUnconfirmed(generation: flow.generation - 1)).isEmpty)
        #expect(flow.screen == .starting(.connecting))
    }
}

@Suite("Launch flow: session")
struct LaunchFlowSessionTests {
    @Test func outcomesMapToScreens() {
        let off = me("none", auth: false)
        let table: [(LaunchOutcome, LaunchScreen, [LaunchEffect])] = [
            (.shellSignInOff(off), .shell(off), [.openShell(off)]),
            (.shellAuthenticated(me()), .shell(me()), [.openShell(me())]),
            (.signIn(clearStoredSession: false, message: nil), .signIn, []),
            (.forceTwoFactor(me(limited: true)), .forcedTwoFactor, [.beginTwoFactor]),
            (.forceTwoFactor(nil), .forcedTwoFactor, [.beginTwoFactor]),
        ]
        for (outcome, screen, effects) in table {
            var flow = connected()
            #expect(flow.handle(.session(outcome, generation: flow.generation)) == effects)
            #expect(flow.screen == screen)
        }
    }

    @Test func rejectedAndUnreachableNeverOpenAShell() {
        var flow = connected()
        _ = flow.handle(.session(.backendRejectedApp, generation: flow.generation))
        guard case let .failed(rejected) = flow.screen else { Issue.record("expected failure"); return }
        #expect(rejected.title == "This backend isn't accepting this app")

        var other = connected()
        _ = other.handle(.session(.serverUnreachable(message: "boom"), generation: other.generation))
        #expect(other.screen == .failed(LaunchFailure(title: "Can't reach the server", message: "boom")))
    }

    @Test func unreachableRetryReconnectsWithoutRespawning() {
        var flow = connected(port: 11)
        _ = flow.handle(.session(.serverUnreachable(message: "boom"), generation: flow.generation))
        #expect(flow.handle(.retry) == [.connect(EngineEndpoint(port: 11, guardianPID: 42), generation: flow.generation)])
        #expect(flow.screen == .starting(.connecting))
    }

    @Test func anEngineRestartReplacesTheUnreachableCard() {
        var flow = connected(port: 11)
        _ = flow.handle(.session(.serverUnreachable(message: "boom"), generation: flow.generation))
        _ = flow.handle(.engine(.restarting(attempt: 1, delay: 1, reason: "x"), logTail: ""))
        #expect(flow.screen == .starting(.engine))
        #expect(flow.handle(.retry).isEmpty)
    }

    @Test func aRouteSavedAtSignOutCanBeRestored() {
        let routes: [AppRoute] = [
            .live(cameraID: nil), .live(cameraID: "2"), .playback(cameraID: "1", epochSeconds: 1_700_000_000),
            .events, .settings(tab: .security), .account,
        ]
        for route in routes {
            #expect(DeepLinkParser.parse(string: route.hashPath) == route)
        }
    }

    @Test func staleSessionAnswerIsIgnored() {
        var flow = connected()
        let stale = flow.generation
        _ = flow.handle(.engine(.restarting(attempt: 1, delay: 1, reason: "x"), logTail: ""))
        #expect(flow.handle(.session(.shellAuthenticated(me()), generation: stale)).isEmpty)
        #expect(flow.screen == .starting(.engine))
    }

    @Test func losingTheSessionLeavesTheShell() {
        var flow = inShell()
        #expect(flow.handle(.session(.signIn(clearStoredSession: false, message: nil), generation: flow.generation)) == [.closeShell])
        #expect(flow.screen == .signIn)
    }

    @Test func limitedSessionLeavesTheShellAndSetupStartsOnce() {
        var flow = inShell()
        #expect(flow.handle(.session(.forceTwoFactor(nil), generation: flow.generation)) == [.closeShell, .beginTwoFactor])
        #expect(flow.handle(.session(.forceTwoFactor(nil), generation: flow.generation)).isEmpty)
        #expect(flow.screen == .forcedTwoFactor)
    }

    @Test func trustedNetworkCanSignInAndGoBack() {
        let bypass = me("bypass", role: "viewer")
        var flow = inShell(bypass)
        #expect(flow.handle(.signInRequested).isEmpty)
        #expect(flow.screen == .signIn)
        #expect(flow.canCancelSignIn)
        #expect(flow.handle(.signInCancelled) == [.openShell(bypass)])
        #expect(flow.screen == .shell(bypass))
        #expect(!flow.canCancelSignIn)
    }

    @Test func aRevokedSessionCannotGoBackToTheShell() {
        var flow = inShell()
        _ = flow.handle(.session(.signIn(clearStoredSession: false, message: nil), generation: flow.generation))
        #expect(!flow.canCancelSignIn)
        #expect(flow.handle(.signInCancelled).isEmpty)
        #expect(flow.screen == .signIn)
    }

    @Test func onlyATrustedNetworkSessionMayStepAside() {
        var flow = inShell(me())
        #expect(flow.handle(.signInRequested).isEmpty)
        #expect(flow.screen == .shell(me()))
    }
}

@Suite("Launch flow: reset sign-in")
struct LaunchFlowResetTests {
    private func atSignIn() -> LaunchFlow {
        var flow = connected()
        _ = flow.handle(.session(.signIn(clearStoredSession: false, message: nil), generation: flow.generation))
        return flow
    }

    @Test func engineStopsOnlyAfterTheMacUserAuthenticated() {
        var flow = atSignIn()
        #expect(flow.handle(.resetRequested) == [.authorizeReset])
        #expect(flow.screen == .signIn)
        #expect(flow.handle(.resetAuthorized) == [.stopEngineForReset])
        #expect(flow.screen == .starting(.stoppingForReset))
        _ = flow.handle(.engine(.stopped, logTail: ""))
        #expect(flow.screen == .starting(.stoppingForReset))
        #expect(flow.handle(.engineStoppedForReset).isEmpty)
        #expect(flow.screen == .resetSignIn)
    }

    @Test func finishingRestartsAndReturnsToSignIn() {
        var flow = atSignIn()
        _ = flow.handle(.resetRequested)
        _ = flow.handle(.resetAuthorized)
        _ = flow.handle(.engineStoppedForReset)
        #expect(flow.handle(.resetFinished) == [.startEngine])
        #expect(flow.screen == .starting(.engine))
        _ = flow.handle(.engine(.healthy(port: 3, spawnedPID: 4), logTail: ""))
        _ = flow.handle(.session(.signIn(clearStoredSession: false, message: nil), generation: flow.generation))
        #expect(flow.screen == .signIn)
    }

    @Test func deniedOrUnrequestedAuthorizationStopsNothing() {
        var flow = atSignIn()
        #expect(flow.handle(.resetAuthorized).isEmpty)
        _ = flow.handle(.resetRequested)
        #expect(flow.handle(.resetDenied).isEmpty)
        #expect(flow.handle(.resetAuthorized).isEmpty)
        #expect(flow.screen == .signIn)
    }

    @Test func notOfferedInTheShellOrWithoutASupervisor() {
        var shell = inShell()
        #expect(shell.handle(.resetRequested).isEmpty)
        var external = LaunchFlow()
        _ = external.handle(.begin)
        _ = external.handle(.externalBackend(port: 9))
        _ = external.handle(.session(.signIn(clearStoredSession: false, message: nil), generation: external.generation))
        #expect(!external.canResetSignIn)
        #expect(external.handle(.resetRequested).isEmpty)
    }
}
