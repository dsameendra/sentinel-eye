import Darwin
import Foundation

public enum SupervisorConstants {
    public static let startTimeoutSeconds: TimeInterval = 60
    public static let startPollIntervalSeconds: TimeInterval = 0.5
    public static let healthProbeIntervalSeconds: TimeInterval = 1.0
    public static let consecutiveProbeFailuresToRestart: Int = 2
    public static let go2rtcDownRestartSeconds: TimeInterval = 30
    public static let healthyResetSeconds: TimeInterval = 30
    public static let backOffScheduleSeconds: [TimeInterval] = [1, 2, 4, 8, 16, 30, 30]
    public static let securityRespawnLimit: Int = 3
    public static let securityRespawnWindowSeconds: TimeInterval = 60
    public static let guardianDeathKillGraceSeconds: TimeInterval = 2
    public static let wakeProbeDelaySeconds: TimeInterval = 1
}

public enum SupervisorState: Equatable, Sendable {
    case idle
    case starting(port: UInt16, elapsed: TimeInterval)
    case healthy(port: UInt16, spawnedPID: pid_t)
    case restarting(attempt: Int, delay: TimeInterval, reason: String)
    case failed(message: String, logTail: String, waitingForRetry: Bool)
    case stopped
}

public enum HealthProbeResult: Equatable, Sendable {
    case healthy
    case go2rtcDown
    case failed(reason: String)
}

public enum SecurityFailureReason: Equatable, Sendable {
    case failedHello(port: UInt16)
    case unownedListener(port: UInt16)
}

public enum SupervisorEffect: Equatable, Sendable {
    case pickPortAndSpawn(port: PortAllocation, reason: String)
    case scheduleStartPoll(after: TimeInterval)
    case scheduleHealthProbe(after: TimeInterval)
    case scheduleRestart(after: TimeInterval, attempt: Int)
    case killGroup(pgid: pid_t, signal: Int32, mechanism: String)
    case scheduleKillEscalation(pgid: pid_t, after: TimeInterval)
    case emitReconnect
    case log(message: String, mechanism: String?)
}

/// Pure, virtual-clock state machine implementing the Supervisor policy
/// (AC-103, AC-104, AC-105, AC-111, AC-131, AC-020).
public struct SupervisorStateMachine: Sendable {
    public private(set) var state: SupervisorState = .idle
    public private(set) var spawnedPID: pid_t?
    public private(set) var guardianPGID: pid_t?
    public private(set) var currentAllocation: PortAllocation?
    public private(set) var probesPausedForSleep: Bool = false

    private var startTime: TimeInterval
    private var healthySince: TimeInterval?
    private var go2rtcDownSince: TimeInterval?
    private var consecutiveProbeFailures: Int = 0
    private var restartAttempt: Int = 0
    private var securityFailureTimestamps: [TimeInterval] = []

    public init(now: TimeInterval = 0) {
        self.startTime = now
    }

    public mutating func start(portAllocation: PortAllocation, now: TimeInterval) -> [SupervisorEffect] {
        currentAllocation = portAllocation
        spawnedPID = nil
        guardianPGID = nil
        startTime = now
        healthySince = nil
        go2rtcDownSince = nil
        consecutiveProbeFailures = 0
        probesPausedForSleep = false
        state = .starting(port: portAllocation.serverPort, elapsed: 0)
        return [
            .log(message: "starting backend on port \(portAllocation.serverPort)", mechanism: "start"),
            .pickPortAndSpawn(port: portAllocation, reason: "start"),
            .scheduleStartPoll(after: SupervisorConstants.startPollIntervalSeconds),
        ]
    }

    public mutating func recordSpawned(pid: pid_t, pgid: pid_t) {
        spawnedPID = pid
        guardianPGID = pgid
    }

    public mutating func handleHealthProbe(_ result: HealthProbeResult, now: TimeInterval) -> [SupervisorEffect] {
        if probesPausedForSleep {
            return []
        }

        switch state {
        case .idle, .stopped, .failed, .restarting:
            return []
        case .starting:
            switch result {
            case .healthy:
                return transitionToHealthy(now: now)
            case .go2rtcDown:
                return handleStartTimeoutTick(now: now)
            case .failed:
                return handleStartTimeoutTick(now: now)
            }
        case .healthy:
            switch result {
            case .healthy:
                return transitionToHealthy(now: now)
            case .go2rtcDown:
                consecutiveProbeFailures = 0
                if go2rtcDownSince == nil {
                    go2rtcDownSince = now
                }
                if let downSince = go2rtcDownSince,
                   now - downSince >= SupervisorConstants.go2rtcDownRestartSeconds {
                    return beginRestart(reason: "go2rtc reported down for >= \(Int(SupervisorConstants.go2rtcDownRestartSeconds))s", now: now)
                }
                return [.scheduleHealthProbe(after: SupervisorConstants.healthProbeIntervalSeconds)]
            case let .failed(reason):
                healthySince = nil
                consecutiveProbeFailures += 1
                if consecutiveProbeFailures >= SupervisorConstants.consecutiveProbeFailuresToRestart {
                    return beginRestart(reason: reason, now: now)
                }
                return [
                    .log(message: "health probe failed (\(consecutiveProbeFailures)/\(SupervisorConstants.consecutiveProbeFailuresToRestart)): \(reason)", mechanism: nil),
                    .scheduleHealthProbe(after: SupervisorConstants.healthProbeIntervalSeconds),
                ]
            }
        }
    }

    public mutating func handleStartTimeoutTick(now: TimeInterval) -> [SupervisorEffect] {
        guard case let .starting(port, _) = state else {
            return []
        }
        let elapsed = max(0, now - startTime)
        if elapsed < SupervisorConstants.startTimeoutSeconds {
            state = .starting(port: port, elapsed: elapsed)
            return [.scheduleStartPoll(after: SupervisorConstants.startPollIntervalSeconds)]
        }

        var effects: [SupervisorEffect] = []
        if let pgid = guardianPGID, pgid > 0 {
            effects.append(.killGroup(pgid: pgid, signal: SIGTERM, mechanism: "start-timeout"))
            effects.append(.scheduleKillEscalation(pgid: pgid, after: SupervisorConstants.guardianDeathKillGraceSeconds))
        }
        let message = "Can't start the video engine. It didn't respond within \(Int(SupervisorConstants.startTimeoutSeconds)) seconds."
        state = .failed(message: message, logTail: "", waitingForRetry: true)
        effects.append(.log(message: message, mechanism: "start-timeout"))
        return effects
    }

    public mutating func handleRestartTimerFired(portAllocation: PortAllocation, now: TimeInterval) -> [SupervisorEffect] {
        currentAllocation = portAllocation
        spawnedPID = nil
        guardianPGID = nil
        startTime = now
        healthySince = nil
        go2rtcDownSince = nil
        consecutiveProbeFailures = 0
        state = .starting(port: portAllocation.serverPort, elapsed: 0)
        return [
            .log(message: "respawning backend on port \(portAllocation.serverPort)", mechanism: "restart"),
            .pickPortAndSpawn(port: portAllocation, reason: "restart"),
            .scheduleStartPoll(after: SupervisorConstants.startPollIntervalSeconds),
        ]
    }

    public mutating func handleSecurityFailure(
        _ reason: SecurityFailureReason,
        portAllocation: @autoclosure () -> PortAllocation,
        now: TimeInterval
    ) -> [SupervisorEffect] {
        securityFailureTimestamps = securityFailureTimestamps.filter {
            now - $0 < SupervisorConstants.securityRespawnWindowSeconds
        }

        var effects: [SupervisorEffect] = []
        if let pgid = guardianPGID, pgid > 0 {
            effects.append(.killGroup(pgid: pgid, signal: SIGTERM, mechanism: "security-failure"))
            effects.append(.scheduleKillEscalation(pgid: pgid, after: SupervisorConstants.guardianDeathKillGraceSeconds))
        }

        let description: String
        switch reason {
        case let .failedHello(port):
            description = "failed hello verification on port \(port)"
        case let .unownedListener(port):
            description = "unowned listener detected on port \(port)"
        }

        if securityFailureTimestamps.count >= SupervisorConstants.securityRespawnLimit {
            let message = "Can't start the video engine securely after repeated \(description) failures. Waiting for retry."
            state = .failed(message: message, logTail: "", waitingForRetry: true)
            effects.append(.log(message: message, mechanism: "security-rate-limit"))
            return effects
        }

        securityFailureTimestamps.append(now)
        let allocation = portAllocation()
        currentAllocation = allocation
        spawnedPID = nil
        guardianPGID = nil
        startTime = now
        healthySince = nil
        go2rtcDownSince = nil
        consecutiveProbeFailures = 0
        state = .starting(port: allocation.serverPort, elapsed: 0)
        effects.append(.log(message: "security respawn due to \(description)", mechanism: "security-failure"))
        effects.append(.pickPortAndSpawn(port: allocation, reason: "security-failure"))
        effects.append(.scheduleStartPoll(after: SupervisorConstants.startPollIntervalSeconds))
        return effects
    }

    public mutating func handleGuardianExit(pgid: pid_t, normalCleanup: Bool, now: TimeInterval) -> [SupervisorEffect] {
        if guardianPGID == pgid {
            spawnedPID = nil
            guardianPGID = nil
        }
        if normalCleanup {
            return [.log(message: "guardian \(pgid) exited cleanly", mechanism: nil)]
        }
        guard pgid > 0 else {
            return []
        }
        return [
            .log(message: "guardian-exit: guardian \(pgid) exited unexpectedly; killing process group \(pgid)", mechanism: "guardian-exit"),
            .killGroup(pgid: pgid, signal: SIGTERM, mechanism: "guardian-exit"),
            .scheduleKillEscalation(pgid: pgid, after: SupervisorConstants.guardianDeathKillGraceSeconds),
        ]
    }

    public mutating func handleWillSleep(now: TimeInterval) -> [SupervisorEffect] {
        probesPausedForSleep = true
        return [.log(message: "system will sleep; pausing health probes", mechanism: "sleep")]
    }

    public mutating func handleDidWake(now: TimeInterval) -> [SupervisorEffect] {
        probesPausedForSleep = false
        consecutiveProbeFailures = 0
        go2rtcDownSince = nil

        switch state {
        case .starting, .healthy:
            return [
                .log(message: "system did wake; probing backend immediately", mechanism: "wake"),
                .scheduleHealthProbe(after: SupervisorConstants.wakeProbeDelaySeconds),
                .emitReconnect,
            ]
        case .restarting:
            return [
                .log(message: "system did wake while restarting; keeping restart timer", mechanism: "wake"),
                .emitReconnect,
            ]
        case .idle, .stopped, .failed:
            return [
                .log(message: "system did wake in state \(state); skipping probe", mechanism: "wake"),
            ]
        }
    }

    public mutating func retry(portAllocation: PortAllocation, now: TimeInterval) -> [SupervisorEffect] {
        restartAttempt = 0
        securityFailureTimestamps.removeAll()
        return start(portAllocation: portAllocation, now: now)
    }

    public mutating func stop(now: TimeInterval) -> [SupervisorEffect] {
        var effects: [SupervisorEffect] = []
        if let pgid = guardianPGID, pgid > 0 {
            effects.append(.killGroup(pgid: pgid, signal: SIGTERM, mechanism: "stop"))
            effects.append(.scheduleKillEscalation(pgid: pgid, after: SupervisorConstants.guardianDeathKillGraceSeconds))
        }
        spawnedPID = nil
        guardianPGID = nil
        probesPausedForSleep = false
        state = .stopped
        effects.append(.log(message: "supervisor stopped", mechanism: "stop"))
        return effects
    }

    // MARK: - Helpers

    private mutating func transitionToHealthy(now: TimeInterval) -> [SupervisorEffect] {
        consecutiveProbeFailures = 0
        go2rtcDownSince = nil
        if healthySince == nil {
            healthySince = now
        }
        if let since = healthySince, now - since >= SupervisorConstants.healthyResetSeconds {
            restartAttempt = 0
        }
        state = .healthy(port: currentAllocation?.serverPort ?? 0, spawnedPID: spawnedPID ?? 0)
        return [.scheduleHealthProbe(after: SupervisorConstants.healthProbeIntervalSeconds)]
    }

    private mutating func beginRestart(reason: String, now: TimeInterval) -> [SupervisorEffect] {
        let index = min(restartAttempt, SupervisorConstants.backOffScheduleSeconds.count - 1)
        let delay = SupervisorConstants.backOffScheduleSeconds[index]
        restartAttempt += 1
        let attempt = restartAttempt
        consecutiveProbeFailures = 0
        go2rtcDownSince = nil
        healthySince = nil
        state = .restarting(attempt: attempt, delay: delay, reason: reason)

        var effects: [SupervisorEffect] = []
        if let pgid = guardianPGID, pgid > 0 {
            effects.append(.killGroup(pgid: pgid, signal: SIGTERM, mechanism: "health-restart"))
            effects.append(.scheduleKillEscalation(pgid: pgid, after: SupervisorConstants.guardianDeathKillGraceSeconds))
        }
        effects.append(.log(message: "restarting backend (attempt \(attempt), delay \(delay)s): \(reason)", mechanism: "health-restart"))
        effects.append(.scheduleRestart(after: delay, attempt: attempt))
        return effects
    }
}
