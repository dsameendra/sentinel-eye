// U-24 / AC-103, AC-104, AC-105, AC-111, AC-131, AC-132, AC-020, AC-028, AC-814:
// Pure Supervisor policy, state machine, launch spec, and dev override tests.
//
// Expected public Swift API in SentinelCore (pure Foundation/Darwin, no AppKit/SwiftUI):
//
//   public enum SupervisorConstants {
//       public static let startTimeoutSeconds: TimeInterval        // 60
//       public static let startPollIntervalSeconds: TimeInterval   // 0.5
//       public static let healthProbeIntervalSeconds: TimeInterval // 1.0
//       public static let consecutiveProbeFailuresToRestart: Int   // 2
//       public static let go2rtcDownRestartSeconds: TimeInterval   // 30
//       public static let healthyResetSeconds: TimeInterval        // 30
//       public static let backOffScheduleSeconds: [TimeInterval]   // [1, 2, 4, 8, 16, 30, 30]
//       public static let securityRespawnLimit: Int                // 3
//       public static let securityRespawnWindowSeconds: TimeInterval // 60
//       public static let guardianDeathKillGraceSeconds: TimeInterval // 2
//       public static let wakeProbeDelaySeconds: TimeInterval      // 1
//   }
//
//   public enum SupervisorState: Equatable, Sendable {
//       case idle
//       case starting(port: UInt16, elapsed: TimeInterval)
//       case healthy(port: UInt16, spawnedPID: pid_t)
//       case restarting(attempt: Int, delay: TimeInterval, reason: String)
//       case failed(message: String, logTail: String, waitingForRetry: Bool)
//       case stopped
//   }
//
//   public enum HealthProbeResult: Equatable, Sendable {
//       case healthy                       // HTTP 200, go2rtc: true
//       case go2rtcDown                    // HTTP 200, go2rtc: false
//       case failed(reason: String)        // timeout, non-200, transport error
//   }
//
//   public enum SecurityFailureReason: Equatable, Sendable {
//       case failedHello(port: UInt16)
//       case unownedListener(port: UInt16)
//   }
//
//   public enum SupervisorEffect: Equatable, Sendable {
//       case pickPortAndSpawn(port: PortAllocation, reason: String)
//       case scheduleStartPoll(after: TimeInterval)
//       case scheduleHealthProbe(after: TimeInterval)
//       case scheduleRestart(after: TimeInterval, attempt: Int)
//       case killGroup(pgid: pid_t, signal: Int32, mechanism: String)
//       case scheduleKillEscalation(pgid: pid_t, after: TimeInterval)
//       case emitReconnect
//       case log(message: String, mechanism: String?)
//   }
//
//   public struct SupervisorStateMachine: Sendable {
//       public private(set) var state: SupervisorState
//       public private(set) var spawnedPID: pid_t?
//       public private(set) var guardianPGID: pid_t?
//       public private(set) var currentAllocation: PortAllocation?
//       public private(set) var probesPausedForSleep: Bool
//
//       public init(now: TimeInterval = 0)
//       public mutating func start(portAllocation: PortAllocation, now: TimeInterval) -> [SupervisorEffect]
//       public mutating func recordSpawned(pid: pid_t, pgid: pid_t)
//       public mutating func handleHealthProbe(_ result: HealthProbeResult, now: TimeInterval) -> [SupervisorEffect]
//       public mutating func handleStartTimeoutTick(now: TimeInterval) -> [SupervisorEffect]
//       public mutating func handleRestartTimerFired(portAllocation: PortAllocation, now: TimeInterval) -> [SupervisorEffect]
//       public mutating func handleSecurityFailure(
//           _ reason: SecurityFailureReason,
//           portAllocation: @autoclosure () -> PortAllocation,
//           now: TimeInterval
//       ) -> [SupervisorEffect]
//       public mutating func handleGuardianExit(pgid: pid_t, normalCleanup: Bool, now: TimeInterval) -> [SupervisorEffect]
//       public mutating func handleWillSleep(now: TimeInterval) -> [SupervisorEffect]
//       public mutating func handleDidWake(now: TimeInterval) -> [SupervisorEffect]
//       public mutating func retry(portAllocation: PortAllocation, now: TimeInterval) -> [SupervisorEffect]
//       public mutating func stop(now: TimeInterval) -> [SupervisorEffect]
//   }
//
//   public struct GuardianLaunchConfig: Sendable, Equatable {
//       public let pythonPath: String
//       public let launchPyPath: String
//       public let guardianPyPath: String
//       public let appPID: pid_t
//       public let graceSeconds: Int
//       public let serverPort: UInt16
//       public let lanBindAddress: String?
//       public let webrtcPort: UInt16
//       public let webrtcBind: String
//       public let dataDirectory: String
//       public let bundleFFmpegPath: String
//       public let bundleFFprobePath: String
//       public let go2rtcPath: String
//       public let version: String
//       public let appSecret: String
//       public let bundleResourcesBinPath: String
//       public let homeDirectory: String
//       public let temporaryDirectory: String
//       public init(
//           pythonPath: String,
//           launchPyPath: String,
//           guardianPyPath: String,
//           appPID: pid_t,
//           graceSeconds: Int,
//           serverPort: UInt16,
//           lanBindAddress: String?,
//           webrtcPort: UInt16,
//           webrtcBind: String,
//           dataDirectory: String,
//           bundleFFmpegPath: String,
//           bundleFFprobePath: String,
//           go2rtcPath: String,
//           version: String,
//           appSecret: String,
//           bundleResourcesBinPath: String,
//           homeDirectory: String,
//           temporaryDirectory: String
//       )
//   }
//
//   public struct GuardianLaunchSpec: Equatable, Sendable {
//       public let arguments: [String]
//       public let environment: [String: String]
//       public let ffmpegSymlinkPath: String
//       public let ffprobeSymlinkPath: String
//   }
//
//   public enum GuardianLaunchBuilder {
//       public static func build(_ config: GuardianLaunchConfig) -> GuardianLaunchSpec
//   }
//
//   #if DEBUG
//   public enum DevBackendOverride {
//       public static let environmentKey: String // "SENTINEL_EYE_DEV_BACKEND_URL"
//       public static func parse(from environment: [String: String]) -> URL?
//   }
//   #endif

import Darwin
import Foundation
import Testing

@testable import SentinelCore

private func makeSampleAllocation(server: UInt16, webrtc: UInt16) -> PortAllocation {
    PortAllocation(serverPort: server, webrtcPort: webrtc)
}

private func makeSampleLaunchConfig(
    lanBindAddress: String? = nil,
    serverPort: UInt16 = 49200,
    webrtcPort: UInt16 = 49201,
    bundleFFmpegPath: String = "/Users/tester/Library/Application Support/Sentinel Eye/ffmpeg",
    bundleFFprobePath: String = "/Users/tester/Library/Application Support/Sentinel Eye/ffprobe",
    temporaryDirectory: String = "/var/folders/test/T"
) -> GuardianLaunchConfig {
    GuardianLaunchConfig(
        pythonPath: "/Users/tester/Library/Application Support/Sentinel Eye/python3.14",
        launchPyPath: "/Users/tester/Library/Application Support/Sentinel Eye/launch.py",
        guardianPyPath: "/Users/tester/Library/Application Support/Sentinel Eye/guardian.py",
        appPID: 4242,
        graceSeconds: 8,
        serverPort: serverPort,
        lanBindAddress: lanBindAddress,
        webrtcPort: webrtcPort,
        webrtcBind: lanBindAddress ?? "127.0.0.1",
        dataDirectory: "/Users/tester/Library/Application Support/SentinelEye",
        bundleFFmpegPath: bundleFFmpegPath,
        bundleFFprobePath: bundleFFprobePath,
        go2rtcPath: "/Users/tester/Library/Application Support/Sentinel Eye/bin/go2rtc",
        version: "0.1.0",
        appSecret: String(repeating: "s", count: 43),
        bundleResourcesBinPath: "/Users/tester/Library/Application Support/Sentinel Eye/bin",
        homeDirectory: "/Users/tester",
        temporaryDirectory: temporaryDirectory
    )
}

@Suite("Supervisor back-off and health policy (AC-103, AC-104)")
struct SupervisorPolicyTests {
    @Test("constants match SPEC AC-103, AC-104, AC-020, AC-131, AC-111")
    func constantsMatchSpec() {
        #expect(SupervisorConstants.startTimeoutSeconds == 60)
        #expect(SupervisorConstants.startPollIntervalSeconds == 0.5)
        #expect(SupervisorConstants.healthProbeIntervalSeconds == 1.0)
        #expect(SupervisorConstants.consecutiveProbeFailuresToRestart == 2)
        #expect(SupervisorConstants.go2rtcDownRestartSeconds == 30)
        #expect(SupervisorConstants.healthyResetSeconds == 30)
        #expect(SupervisorConstants.backOffScheduleSeconds == [1, 2, 4, 8, 16, 30, 30])
        #expect(SupervisorConstants.securityRespawnLimit == 3)
        #expect(SupervisorConstants.securityRespawnWindowSeconds == 60)
        #expect(SupervisorConstants.guardianDeathKillGraceSeconds == 2)
        #expect(SupervisorConstants.wakeProbeDelaySeconds == 1)
    }

    @Test("back-off sequence is 1, 2, 4, 8, 16, 30, 30 seconds and resets after 30 s healthy")
    func backOffSequenceAndReset() {
        var sm = SupervisorStateMachine(now: 0)
        var t: TimeInterval = 0
        let expectedDelays: [TimeInterval] = [1, 2, 4, 8, 16, 30, 30]

        _ = sm.start(portAllocation: makeSampleAllocation(server: 49100, webrtc: 49101), now: t)
        sm.recordSpawned(pid: 1000, pgid: 1000)
        _ = sm.handleHealthProbe(.healthy, now: t)

        for (index, expectedDelay) in expectedDelays.enumerated() {
            t += 1
            let firstFail = sm.handleHealthProbe(.failed(reason: "timeout"), now: t)
            #expect(!firstFail.contains { if case .scheduleRestart = $0 { return true }; return false })

            t += 1
            let secondFail = sm.handleHealthProbe(.failed(reason: "timeout"), now: t)
            let restartDelay: TimeInterval? = secondFail.compactMap { effect in
                if case let .scheduleRestart(after, _) = effect { return after }
                return nil
            }.first
            #expect(restartDelay == expectedDelay, "Attempt \(index + 1) expected delay \(expectedDelay), got \(String(describing: restartDelay))")

            t += expectedDelay
            let nextAlloc = makeSampleAllocation(server: UInt16(49200 + index * 2), webrtc: UInt16(49201 + index * 2))
            _ = sm.handleRestartTimerFired(portAllocation: nextAlloc, now: t)
            sm.recordSpawned(pid: pid_t(1001 + index), pgid: pid_t(1001 + index))
            _ = sm.handleHealthProbe(.healthy, now: t)
        }

        // Stay healthy for 30 s so back-off resets to 1 s.
        t += 30
        _ = sm.handleHealthProbe(.healthy, now: t)

        t += 1
        _ = sm.handleHealthProbe(.failed(reason: "timeout"), now: t)
        t += 1
        let afterReset = sm.handleHealthProbe(.failed(reason: "timeout"), now: t)
        let resetDelay: TimeInterval? = afterReset.compactMap { effect in
            if case let .scheduleRestart(after, _) = effect { return after }
            return nil
        }.first
        #expect(resetDelay == 1)
    }

    @Test("single failed anonymous GET /api/status probe does not restart; two consecutive trigger restart")
    func twoConsecutiveFailedProbesRestart() {
        var sm = SupervisorStateMachine(now: 0)
        _ = sm.start(portAllocation: makeSampleAllocation(server: 49300, webrtc: 49301), now: 0)
        sm.recordSpawned(pid: 2000, pgid: 2000)
        _ = sm.handleHealthProbe(.healthy, now: 1)

        // One failure -> no restart.
        let oneFail = sm.handleHealthProbe(.failed(reason: "http 500"), now: 2)
        #expect(!oneFail.contains { if case .scheduleRestart = $0 { return true }; return false })
        #expect(!oneFail.contains { if case .killGroup = $0 { return true }; return false })

        // Healthy resets consecutive failure count.
        let recovered = sm.handleHealthProbe(.healthy, now: 3)
        #expect(!recovered.contains { if case .scheduleRestart = $0 { return true }; return false })

        // Another single failure -> still no restart.
        let failAgain = sm.handleHealthProbe(.failed(reason: "connection refused"), now: 4)
        #expect(!failAgain.contains { if case .scheduleRestart = $0 { return true }; return false })

        // Second consecutive failure -> restart triggered.
        let secondFail = sm.handleHealthProbe(.failed(reason: "connection refused"), now: 5)
        let didRestart = secondFail.contains {
            if case .scheduleRestart = $0 { return true }
            return false
        }
        #expect(didRestart)
        if case let .restarting(_, delay, _) = sm.state {
            #expect(delay == 1)
        } else {
            Issue.record("Expected restarting state, got \(sm.state)")
        }
    }

    @Test("one go2rtc: false probe does nothing; sustained 30 s triggers restart")
    func singleGo2rtcFalseDoesNothing() {
        var sm = SupervisorStateMachine(now: 0)
        _ = sm.start(portAllocation: makeSampleAllocation(server: 49310, webrtc: 49311), now: 0)
        sm.recordSpawned(pid: 2010, pgid: 2010)
        _ = sm.handleHealthProbe(.healthy, now: 1)

        let singleDown = sm.handleHealthProbe(.go2rtcDown, now: 2)
        #expect(!singleDown.contains { if case .scheduleRestart = $0 { return true }; return false })
        #expect(!singleDown.contains { if case .killGroup = $0 { return true }; return false })
        if case .healthy = sm.state {
            // Expected
        } else {
            Issue.record("Expected healthy state after single go2rtc:false, got \(sm.state)")
        }

        // Still down at +29 s -> no restart yet.
        let at29 = sm.handleHealthProbe(.go2rtcDown, now: 31)
        #expect(!at29.contains { if case .scheduleRestart = $0 { return true }; return false })

        // Down for >= 30 s (from t=2 to t=32) -> triggers restart.
        let at30 = sm.handleHealthProbe(.go2rtcDown, now: 32)
        #expect(at30.contains { if case .scheduleRestart = $0 { return true }; return false })
    }

    @Test("60 s start timeout kills group and transitions to failed waiting for retry")
    func startTimeoutTriggersFailure() {
        var sm = SupervisorStateMachine(now: 0)
        let startEffects = sm.start(portAllocation: makeSampleAllocation(server: 49320, webrtc: 49321), now: 0)
        #expect(startEffects.contains { if case .scheduleStartPoll(after: 0.5) = $0 { return true }; return false })
        sm.recordSpawned(pid: 2020, pgid: 2020)

        // At 59.5 s still starting.
        let beforeTimeout = sm.handleStartTimeoutTick(now: 59.5)
        #expect(!beforeTimeout.contains { if case .killGroup = $0 { return true }; return false })
        if case .starting = sm.state {
            // Expected
        } else {
            Issue.record("Expected starting state before 60 s, got \(sm.state)")
        }

        // At 60.0 s timeout fires.
        let onTimeout = sm.handleStartTimeoutTick(now: 60.0)
        #expect(onTimeout.contains {
            if case let .killGroup(pgid, _, _) = $0 { return pgid == 2020 }
            return false
        })
        if case let .failed(message, _, waitingForRetry) = sm.state {
            #expect(message.contains("Can't start the video engine"))
            #expect(waitingForRetry)
        } else {
            Issue.record("Expected failed state waiting for retry at 60 s, got \(sm.state)")
        }
    }

    @Test("every respawn records a newly picked port allocation")
    func respawnRePicksPort() {
        var sm = SupervisorStateMachine(now: 0)
        let alloc1 = makeSampleAllocation(server: 49400, webrtc: 49401)
        let alloc2 = makeSampleAllocation(server: 49410, webrtc: 49411)
        let alloc3 = makeSampleAllocation(server: 49420, webrtc: 49421)

        let e1 = sm.start(portAllocation: alloc1, now: 0)
        #expect(e1.contains {
            if case let .pickPortAndSpawn(port, _) = $0 { return port == alloc1 }
            return false
        })
        #expect(sm.currentAllocation == alloc1)
        sm.recordSpawned(pid: 3001, pgid: 3001)
        _ = sm.handleHealthProbe(.healthy, now: 1)

        _ = sm.handleHealthProbe(.failed(reason: "eof"), now: 2)
        _ = sm.handleHealthProbe(.failed(reason: "eof"), now: 3)

        let e2 = sm.handleRestartTimerFired(portAllocation: alloc2, now: 4)
        #expect(e2.contains {
            if case let .pickPortAndSpawn(port, _) = $0 { return port == alloc2 }
            return false
        })
        #expect(sm.currentAllocation == alloc2)
        sm.recordSpawned(pid: 3002, pgid: 3002)
        _ = sm.handleHealthProbe(.healthy, now: 5)

        _ = sm.handleHealthProbe(.failed(reason: "eof"), now: 6)
        _ = sm.handleHealthProbe(.failed(reason: "eof"), now: 7)

        let e3 = sm.handleRestartTimerFired(portAllocation: alloc3, now: 9)
        #expect(e3.contains {
            if case let .pickPortAndSpawn(port, _) = $0 { return port == alloc3 }
            return false
        })
        #expect(sm.currentAllocation == alloc3)
    }

    @Test("security respawns after failed hello or unowned listener are rate-limited to 3 per minute (AC-020)")
    func securityRespawnRateLimit() {
        var sm = SupervisorStateMachine(now: 0)
        _ = sm.start(portAllocation: makeSampleAllocation(server: 49500, webrtc: 49501), now: 0)
        sm.recordSpawned(pid: 4000, pgid: 4000)

        var pickCount = 0
        func nextAlloc() -> PortAllocation {
            pickCount += 1
            return makeSampleAllocation(server: UInt16(49510 + pickCount * 2), webrtc: UInt16(49511 + pickCount * 2))
        }

        // First 3 security failures within 60 s trigger respawns with new ports.
        let r1 = sm.handleSecurityFailure(.failedHello(port: 49500), portAllocation: nextAlloc(), now: 5)
        #expect(r1.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(pickCount == 1)

        let r2 = sm.handleSecurityFailure(.unownedListener(port: 49512), portAllocation: nextAlloc(), now: 20)
        #expect(r2.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(pickCount == 2)

        let r3 = sm.handleSecurityFailure(.failedHello(port: 49514), portAllocation: nextAlloc(), now: 40)
        #expect(r3.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(pickCount == 3)

        // 4th security failure within the same 60 s window must NOT respawn; waits for Retry.
        let r4 = sm.handleSecurityFailure(.unownedListener(port: 49516), portAllocation: nextAlloc(), now: 55)
        #expect(!r4.contains { if case .pickPortAndSpawn = $0 { return true }; return false })
        #expect(pickCount == 3)
        if case let .failed(message, _, waitingForRetry) = sm.state {
            #expect(!message.isEmpty)
            #expect(waitingForRetry)
        } else {
            Issue.record("Expected failed state waiting for retry on 4th security failure, got \(sm.state)")
        }

        // User Retry restarts with a fresh allocation.
        let retryAlloc = makeSampleAllocation(server: 49600, webrtc: 49601)
        let retryEffects = sm.retry(portAllocation: retryAlloc, now: 70)
        #expect(retryEffects.contains {
            if case let .pickPortAndSpawn(port, _) = $0 { return port == retryAlloc }
            return false
        })
        if case .starting = sm.state {
            // Expected
        } else {
            Issue.record("Expected starting state after retry, got \(sm.state)")
        }
    }

    @Test("guardian death kills recorded pgid with 2 s TERM->KILL escalation (AC-131)")
    func guardianDeathKillsRecordedPGID() {
        var sm = SupervisorStateMachine(now: 0)
        _ = sm.start(portAllocation: makeSampleAllocation(server: 49700, webrtc: 49701), now: 0)
        sm.recordSpawned(pid: 5123, pgid: 5123)
        #expect(sm.spawnedPID == 5123)
        #expect(sm.guardianPGID == 5123)

        let effects = sm.handleGuardianExit(pgid: 5123, normalCleanup: false, now: 10)
        #expect(effects.contains {
            if case let .killGroup(pgid, sig, mechanism) = $0 {
                return pgid == 5123 && sig == SIGTERM && mechanism == "guardian-exit"
            }
            return false
        })
        #expect(effects.contains {
            if case let .scheduleKillEscalation(pgid, after) = $0 {
                return pgid == 5123 && after == 2
            }
            return false
        })
        #expect(!effects.contains {
            if case let .killGroup(pgid, _, _) = $0 { return pgid <= 0 || pgid != 5123 }
            return false
        })

        // Normal exit after cleanup produces no extra killGroup.
        var cleanSM = SupervisorStateMachine(now: 0)
        _ = cleanSM.start(portAllocation: makeSampleAllocation(server: 49702, webrtc: 49703), now: 0)
        cleanSM.recordSpawned(pid: 5124, pgid: 5124)
        let cleanEffects = cleanSM.handleGuardianExit(pgid: 5124, normalCleanup: true, now: 10)
        #expect(!cleanEffects.contains { if case .killGroup = $0 { return true }; return false })
    }

    @Test("sleep pauses health probes and wake triggers immediate probe within 1 s (AC-111)")
    func sleepAndWake() {
        var sm = SupervisorStateMachine(now: 0)
        _ = sm.start(portAllocation: makeSampleAllocation(server: 49710, webrtc: 49711), now: 0)
        sm.recordSpawned(pid: 5200, pgid: 5200)
        _ = sm.handleHealthProbe(.healthy, now: 1)

        _ = sm.handleWillSleep(now: 5)
        #expect(sm.probesPausedForSleep)

        // Probes while sleeping do not restart.
        let whileAsleep1 = sm.handleHealthProbe(.failed(reason: "asleep"), now: 6)
        let whileAsleep2 = sm.handleHealthProbe(.failed(reason: "asleep"), now: 7)
        #expect(!whileAsleep1.contains { if case .scheduleRestart = $0 { return true }; return false })
        #expect(!whileAsleep2.contains { if case .scheduleRestart = $0 { return true }; return false })

        // Wake clears pause, schedules probe within 1 s, and emits reconnect.
        let wakeEffects = sm.handleDidWake(now: 60)
        #expect(!sm.probesPausedForSleep)
        #expect(wakeEffects.contains {
            if case let .scheduleHealthProbe(after) = $0 { return after <= 1.0 }
            return false
        })
        #expect(wakeEffects.contains(.emitReconnect))
    }
}

@Suite("GuardianLaunchBuilder (AC-132, D-18 rev 2, AC-028)")
struct GuardianLaunchBuilderTests {
    @Test("builds from-scratch allow-listed environment with space-free ffmpeg/ffprobe symlinks")
    func fromScratchEnvironmentAndSymlinks() {
        let config = makeSampleLaunchConfig(
            bundleFFmpegPath: "/Users/tester/Library/Application Support/Sentinel Eye/ffmpeg",
            bundleFFprobePath: "/Users/tester/Library/Application Support/Sentinel Eye/ffprobe",
            temporaryDirectory: "/var/folders/test/T"
        )
        let spec = GuardianLaunchBuilder.build(config)

        #expect(Set(spec.environment.keys) == BackendEnvironment.allowedKeys)
        #expect(spec.environment["SENTINEL_APP_MODE"] == "1")
        #expect(spec.environment["SENTINEL_API_PORT"] == nil)
        #expect(spec.environment["SENTINEL_RTSP_PORT"] == nil)
        #expect(spec.environment["SENTINEL_PORT"] == nil)
        #expect(spec.environment["SENTINEL_HOST"] == nil)

        // Forbidden variables representing polluted app env must never appear.
        let pollutedKeys = [
            "DYLD_INSERT_LIBRARIES",
            "DYLD_LIBRARY_PATH",
            "PYTHONPATH",
            "PYTHONHOME",
            "LD_PRELOAD",
            "HTTP_PROXY",
            "HTTPS_PROXY",
            "ALL_PROXY",
            "NO_PROXY",
        ]
        for key in pollutedKeys {
            #expect(spec.environment[key] == nil, "Expected \(key) absent from guardian env")
        }

        // SENTINEL_FFMPEG and SENTINEL_FFPROBE must be space-free symlinks under TMPDIR.
        let ffmpegEnv = spec.environment["SENTINEL_FFMPEG"] ?? ""
        let ffprobeEnv = spec.environment["SENTINEL_FFPROBE"] ?? ""
        #expect(ffmpegEnv == spec.ffmpegSymlinkPath)
        #expect(ffprobeEnv == spec.ffprobeSymlinkPath)
        #expect(ffmpegEnv.hasPrefix(config.temporaryDirectory))
        #expect(ffprobeEnv.hasPrefix(config.temporaryDirectory))
        #expect(!ffmpegEnv.contains(" "))
        #expect(!ffprobeEnv.contains(" "))
    }

    @Test("launch args invoke launch.py script serve.py for LAN off and LAN on (D-18 rev 2)")
    func launchArgsUseServePy() {
        let offSpec = GuardianLaunchBuilder.build(makeSampleLaunchConfig(lanBindAddress: nil, serverPort: 49200))
        #expect(offSpec.arguments.contains("guardian.py"))
        #expect(offSpec.arguments.contains("script"))
        #expect(offSpec.arguments.contains("serve.py"))
        #expect(offSpec.arguments.contains("--port"))
        #expect(offSpec.arguments.contains("49200"))
        #expect(offSpec.arguments.contains("--bind"))
        #expect(offSpec.arguments.contains("127.0.0.1"))
        #expect(!offSpec.arguments.contains("uvicorn"))
        #expect(!offSpec.arguments.contains("0.0.0.0"))

        let onSpec = GuardianLaunchBuilder.build(makeSampleLaunchConfig(lanBindAddress: "192.168.1.50", serverPort: 18007))
        #expect(onSpec.arguments.contains("serve.py"))
        #expect(onSpec.arguments.contains("18007"))
        #expect(onSpec.arguments.contains("127.0.0.1"))
        #expect(onSpec.arguments.contains("192.168.1.50"))
        #expect(!onSpec.arguments.contains("0.0.0.0"))
    }
}

#if DEBUG
@Suite("DevBackendOverride (AC-814)")
struct DevBackendOverrideTests {
    @Test("accepts loopback URLs in Debug builds only")
    func acceptsLoopbackOnly() {
        #expect(DevBackendOverride.environmentKey == "SENTINEL_EYE_DEV_BACKEND_URL")

        let ipv4 = DevBackendOverride.parse(from: ["SENTINEL_EYE_DEV_BACKEND_URL": "http://127.0.0.1:8081"])
        #expect(ipv4?.absoluteString == "http://127.0.0.1:8081")

        let localhost = DevBackendOverride.parse(from: ["SENTINEL_EYE_DEV_BACKEND_URL": "http://localhost:8081"])
        #expect(localhost?.absoluteString == "http://localhost:8081")

        let ipv6 = DevBackendOverride.parse(from: ["SENTINEL_EYE_DEV_BACKEND_URL": "http://[::1]:8081"])
        #expect(ipv6?.absoluteString == "http://[::1]:8081")

        // Non-loopback or missing must be ignored.
        #expect(DevBackendOverride.parse(from: ["SENTINEL_EYE_DEV_BACKEND_URL": "http://192.168.1.10:8081"]) == nil)
        #expect(DevBackendOverride.parse(from: ["SENTINEL_EYE_DEV_BACKEND_URL": "https://example.com"]) == nil)
        #expect(DevBackendOverride.parse(from: [:]) == nil)
        #expect(DevBackendOverride.parse(from: ["SENTINEL_EYE_DEV_BACKEND_URL": ""]) == nil)
    }
}
#endif
