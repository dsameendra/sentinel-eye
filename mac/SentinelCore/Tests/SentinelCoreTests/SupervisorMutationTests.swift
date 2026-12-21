// U-24 companion mutation-kill tests for survivors M7, M8, M10, M13, M14.

import Darwin
import Foundation
import Testing

@testable import SentinelCore

private func makeMutationAllocation(server: UInt16, webrtc: UInt16) -> PortAllocation {
    PortAllocation(serverPort: server, webrtcPort: webrtc)
}

private func makeMutationLaunchConfig(
    lanBindAddress: String? = nil,
    temporaryDirectory: String = "/var/folders/test/T"
) -> GuardianLaunchConfig {
    GuardianLaunchConfig(
        pythonPath: "/Users/tester/Library/Application Support/Sentinel Eye/python3.14",
        launchPyPath: "/Users/tester/Library/Application Support/Sentinel Eye/launch.py",
        guardianPyPath: "/Users/tester/Library/Application Support/Sentinel Eye/guardian.py",
        appPID: 4242,
        graceSeconds: 8,
        serverPort: 49200,
        lanBindAddress: lanBindAddress,
        webrtcPort: 49201,
        webrtcBind: lanBindAddress ?? "127.0.0.1",
        dataDirectory: "/Users/tester/Library/Application Support/SentinelEye",
        bundleFFmpegPath: "/Users/tester/Library/Application Support/Sentinel Eye/ffmpeg",
        bundleFFprobePath: "/Users/tester/Library/Application Support/Sentinel Eye/ffprobe",
        go2rtcPath: "/Users/tester/Library/Application Support/Sentinel Eye/bin/go2rtc",
        version: "0.1.0",
        appSecret: String(repeating: "s", count: 43),
        bundleResourcesBinPath: "/Users/tester/Library/Application Support/Sentinel Eye/bin",
        homeDirectory: "/Users/tester",
        temporaryDirectory: temporaryDirectory
    )
}

@Suite("Supervisor mutation survivors (M7, M8, M10, M13, M14)")
struct SupervisorMutationTests {
    @Test("M7: security failure timestamps older than 60 s expire so respawn is allowed")
    func securityFailureWindowExpires() {
        var sm = SupervisorStateMachine(now: 0)
        _ = sm.start(portAllocation: makeMutationAllocation(server: 49800, webrtc: 49801), now: 0)
        sm.recordSpawned(pid: 6000, pgid: 6000)

        var pickCount = 0
        func nextAlloc() -> PortAllocation {
            pickCount += 1
            return makeMutationAllocation(server: UInt16(49810 + pickCount * 2), webrtc: UInt16(49811 + pickCount * 2))
        }

        // Three failures inside [10, 30].
        let r1 = sm.handleSecurityFailure(.failedHello(port: 49800), portAllocation: nextAlloc(), now: 10)
        let r2 = sm.handleSecurityFailure(.unownedListener(port: 49812), portAllocation: nextAlloc(), now: 20)
        let r3 = sm.handleSecurityFailure(.failedHello(port: 49814), portAllocation: nextAlloc(), now: 30)
        #expect(r1.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(r2.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(r3.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(pickCount == 3)

        // Advance past the 60 s window for the first failure (71 - 10 = 61 > 60).
        // Only [20, 30] remain inside the window, so the 4th failure must respawn.
        let r4 = sm.handleSecurityFailure(.unownedListener(port: 49816), portAllocation: nextAlloc(), now: 71)
        #expect(r4.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(pickCount == 4)
        if case .starting = sm.state {
            // Expected: not .failed(waitingForRetry: true)
        } else {
            Issue.record("Expected starting state after expired security failure window, got \(sm.state)")
        }

        // A 5th failure at t=75 sees 3 active timestamps [20, 30, 71], so it must fail waiting for retry.
        let r5 = sm.handleSecurityFailure(.failedHello(port: 49818), portAllocation: nextAlloc(), now: 75)
        #expect(!r5.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(pickCount == 4)
        if case let .failed(_, _, waitingForRetry) = sm.state {
            #expect(waitingForRetry)
        } else {
            Issue.record("Expected failed state waiting for retry on 4th failure in active window, got \(sm.state)")
        }
    }

    @Test("M8: handleDidWake while restarting does not emit scheduleHealthProbe")
    func didWakeWhileRestartingDoesNotScheduleHealthProbe() {
        var sm = SupervisorStateMachine(now: 0)
        _ = sm.start(portAllocation: makeMutationAllocation(server: 49840, webrtc: 49841), now: 0)
        sm.recordSpawned(pid: 6100, pgid: 6100)
        _ = sm.handleHealthProbe(.healthy, now: 1)

        // Two consecutive failures move the state machine into .restarting.
        _ = sm.handleHealthProbe(.failed(reason: "eof"), now: 2)
        _ = sm.handleHealthProbe(.failed(reason: "eof"), now: 3)
        guard case .restarting = sm.state else {
            Issue.record("Expected restarting state before wake, got \(sm.state)")
            return
        }

        let wakeEffects = sm.handleDidWake(now: 60)
        #expect(!wakeEffects.contains {
            if case .scheduleHealthProbe = $0 { return true }
            return false
        })

        // Same guarantee when sleep preceded wake while in .restarting.
        _ = sm.handleWillSleep(now: 61)
        let wakeAfterSleep = sm.handleDidWake(now: 120)
        #expect(!wakeAfterSleep.contains {
            if case .scheduleHealthProbe = $0 { return true }
            return false
        })
    }

    @Test("M10: stop() transitions state to .stopped")
    func stopSetsStateToStopped() {
        var fromHealthy = SupervisorStateMachine(now: 0)
        _ = fromHealthy.start(portAllocation: makeMutationAllocation(server: 49850, webrtc: 49851), now: 0)
        fromHealthy.recordSpawned(pid: 6200, pgid: 6200)
        _ = fromHealthy.handleHealthProbe(.healthy, now: 1)
        _ = fromHealthy.stop(now: 5)
        #expect(fromHealthy.state == .stopped)

        var fromStarting = SupervisorStateMachine(now: 0)
        _ = fromStarting.start(portAllocation: makeMutationAllocation(server: 49852, webrtc: 49853), now: 0)
        fromStarting.recordSpawned(pid: 6201, pgid: 6201)
        _ = fromStarting.stop(now: 2)
        #expect(fromStarting.state == .stopped)

        var fromRestarting = SupervisorStateMachine(now: 0)
        _ = fromRestarting.start(portAllocation: makeMutationAllocation(server: 49854, webrtc: 49855), now: 0)
        fromRestarting.recordSpawned(pid: 6202, pgid: 6202)
        _ = fromRestarting.handleHealthProbe(.healthy, now: 1)
        _ = fromRestarting.handleHealthProbe(.failed(reason: "eof"), now: 2)
        _ = fromRestarting.handleHealthProbe(.failed(reason: "eof"), now: 3)
        _ = fromRestarting.stop(now: 4)
        #expect(fromRestarting.state == .stopped)
    }

    @Test("M13: root or empty temporaryDirectory falls back to /tmp/sentinel-eye-bin/")
    func temporaryDirectoryFallback() {
        for tempDir in ["/", ""] {
            let spec = GuardianLaunchBuilder.build(makeMutationLaunchConfig(temporaryDirectory: tempDir))
            #expect(spec.ffmpegSymlinkPath.hasPrefix("/tmp/sentinel-eye-bin/"), "tempDir=\(tempDir.debugDescription)")
            #expect(spec.ffprobeSymlinkPath.hasPrefix("/tmp/sentinel-eye-bin/"), "tempDir=\(tempDir.debugDescription)")
            #expect(!spec.ffmpegSymlinkPath.hasPrefix("/sentinel-eye-bin/"), "tempDir=\(tempDir.debugDescription)")
            #expect(!spec.ffprobeSymlinkPath.hasPrefix("/sentinel-eye-bin/"), "tempDir=\(tempDir.debugDescription)")
            #expect(spec.environment["SENTINEL_FFMPEG"] == spec.ffmpegSymlinkPath)
            #expect(spec.environment["SENTINEL_FFPROBE"] == spec.ffprobeSymlinkPath)
        }
    }

    @Test("M14: wildcard lanBindAddress values are excluded from --bind arguments")
    func wildcardLanBindExcluded() {
        for wildcard in ["0.0.0.0", "::", "[::]", "*"] {
            let spec = GuardianLaunchBuilder.build(makeMutationLaunchConfig(lanBindAddress: wildcard))
            #expect(!spec.arguments.contains(wildcard), "Wildcard \(wildcard) must not appear in launch args")
            #expect(spec.arguments.contains("--bind"))
            #expect(spec.arguments.contains("127.0.0.1"))

            var bindValues: [String] = []
            for idx in spec.arguments.indices where spec.arguments[idx] == "--bind" {
                let next = spec.arguments.index(after: idx)
                if next < spec.arguments.endIndex {
                    bindValues.append(spec.arguments[next])
                }
            }
            #expect(bindValues == ["127.0.0.1"], "Expected only loopback --bind for wildcard \(wildcard), got \(bindValues)")
        }
    }
}
