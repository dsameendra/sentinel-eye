import AppKit
import Darwin
import Foundation
import Network
import SentinelCore

/// Runtime driver for `SupervisorStateMachine`.
///
/// Uses plain loopback `NWConnection` for anonymous `GET /api/status` health
/// probes per AC-030(b) (no high-level HTTP client APIs).
@MainActor
final class Supervisor: ObservableObject {
    @Published private(set) var state: SupervisorState = .idle {
        didSet { onStateChange?(state) }
    }

    var onReconnect: (() -> Void)?
    /// Called on every assignment, including the `.healthy` republished by each probe.
    var onStateChange: ((SupervisorState) -> Void)?
    /// The guardian's pid (also its process group), for the orphan-sweep record.
    var onSpawn: ((pid_t) -> Void)?
    /// No port could be allocated for a start or retry, so nothing was spawned.
    var onPortFailure: ((PortPickerError) -> Void)?

    private var machine: SupervisorStateMachine
    private let launcher: GuardianLauncher
    private let configProvider: (_ allocation: PortAllocation) -> GuardianLaunchConfig
    private let portAllocator: () throws(PortPickerError) -> PortAllocation
    private let logFilePath: String?
    private let backendLogPath: String?

    private var scheduledTask: Task<Void, Never>?
    private var escalationTasks: [pid_t: Task<Void, Never>] = [:]
    /// Callers of `stop` waiting for the same processes to end; nil when no stop is running.
    private var stopWaiters: [@MainActor @Sendable () -> Void]?
    private nonisolated static let killConfirmSeconds: TimeInterval = 2

    /// `state` already says `.stopped` while the processes are still ending.
    var isStopping: Bool { stopWaiters != nil }
    private nonisolated(unsafe) var sleepObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var wakeObserver: (any NSObjectProtocol)?

    init(
        logFilePath: String? = nil,
        backendLogPath: String? = nil,
        portAllocator: @escaping () throws(PortPickerError) -> PortAllocation = { () throws(PortPickerError) in
            try PortPicker.pick(lanEnabled: false)
        },
        configProvider: @escaping (_ allocation: PortAllocation) -> GuardianLaunchConfig
    ) {
        self.logFilePath = logFilePath
        self.backendLogPath = backendLogPath
        self.portAllocator = portAllocator
        self.configProvider = configProvider
        self.machine = SupervisorStateMachine(now: ProcessInfo.processInfo.systemUptime)

        let path = logFilePath
        self.launcher = GuardianLauncher(logWriter: { message in
            Supervisor.appendLogLine(message, to: path)
        })
        observePowerEvents()
    }

    deinit {
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        scheduledTask?.cancel()
        for task in escalationTasks.values {
            task.cancel()
        }
    }

    func start() {
        guard case .idle = machine.state else { return }
        do {
            let allocation = try portAllocator()
            let effects = machine.start(portAllocation: allocation, now: now())
            state = machine.state
            apply(effects)
        } catch {
            log("Failed to pick ports: \(error)")
            onPortFailure?(error)
        }
    }

    func retry() {
        scheduledTask?.cancel()
        do {
            let allocation = try portAllocator()
            let effects = machine.retry(portAllocation: allocation, now: now())
            state = machine.state
            apply(effects)
        } catch {
            log("Failed to pick ports on retry: \(error)")
            onPortFailure?(error)
        }
    }

    func reportSecurityFailure(_ reason: SecurityFailureReason) {
        let fallback = PortAllocation(serverPort: PortPicker.lanServerPort, webrtcPort: PortPicker.lanWebRTCPort)
        let effects = machine.handleSecurityFailure(
            reason,
            portAllocation: (try? portAllocator()) ?? fallback,
            now: now()
        )
        state = machine.state
        apply(effects)
    }

    /// Calls back on the main queue once every process of this engine is gone.
    func stop(completion: @escaping @MainActor @Sendable () -> Void) {
        guard stopWaiters == nil else {
            stopWaiters?.append(completion)
            return
        }
        stopWaiters = [completion]
        scheduledTask?.cancel()
        scheduledTask = nil
        // Groups of engines that were replaced or failed and may still be dying: this stop takes over killing them.
        var groups = Set(escalationTasks.keys)
        for task in escalationTasks.values {
            task.cancel()
        }
        escalationTasks.removeAll()

        let activePGID = machine.guardianPGID ?? launcher.activeProcess?.pgid
        if let pgid = activePGID, pgid > 0 {
            launcher.markNormalCleanup(pgid: pgid)
            groups.insert(pgid)
        }

        let effects = machine.stop(now: now())
        state = machine.state
        // Signal first: the guardian logs whichever it notices first as the reason it stopped, and a closed pipe
        // means "the app died".
        apply(effects.filter {
            if case .scheduleKillEscalation = $0 { return false }
            return true
        })
        launcher.closeStdinPipe()

        let launcher = self.launcher
        DispatchQueue.global(qos: .utility).async { [groups] in
            let left = Self.waitUntilGone(groups, seconds: SupervisorConstants.guardianDeathKillGraceSeconds)
            for pgid in left {
                launcher.killGroup(pgid: pgid, signal: SIGKILL, mechanism: "stop-escalation")
            }
            _ = Self.waitUntilGone(left, seconds: Self.killConfirmSeconds)
            DispatchQueue.main.async {
                let waiters = self.stopWaiters ?? []
                self.stopWaiters = nil
                waiters.forEach { $0() }
            }
        }
    }

    /// Returns the process groups that still exist after `seconds`.
    private nonisolated static func waitUntilGone(_ groups: Set<pid_t>, seconds: TimeInterval) -> Set<pid_t> {
        let deadline = Date().addingTimeInterval(seconds)
        var left = groups
        while true {
            left = left.filter { !(Darwin.killpg($0, 0) != 0 && errno == ESRCH) }
            guard !left.isEmpty, Date() < deadline else { return left }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    // MARK: - Power Notifications

    private func observePowerEvents() {
        let nc = NSWorkspace.shared.notificationCenter
        sleepObserver = nc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let effects = self.machine.handleWillSleep(now: self.now())
                self.state = self.machine.state
                self.apply(effects)
            }
        }
        wakeObserver = nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let effects = self.machine.handleDidWake(now: self.now())
                self.state = self.machine.state
                self.apply(effects)
            }
        }
    }

    // MARK: - Effect Execution

    private func apply(_ effects: [SupervisorEffect]) {
        for effect in effects {
            switch effect {
            case let .pickPortAndSpawn(port, _):
                spawn(allocation: port)
            case let .scheduleStartPoll(after):
                scheduleProbe(after: after)
            case let .scheduleHealthProbe(after):
                scheduleProbe(after: after)
            case let .scheduleRestart(after, _):
                scheduleRestart(after: after)
            case let .killGroup(pgid, signal, mechanism):
                launcher.killGroup(pgid: pgid, signal: signal, mechanism: mechanism)
            case let .scheduleKillEscalation(pgid, after):
                scheduleKillEscalation(pgid: pgid, after: after)
            case .emitReconnect:
                onReconnect?()
            case let .log(message, mechanism):
                if let mechanism {
                    log("[\(mechanism)] \(message)")
                } else {
                    log(message)
                }
            }
        }
    }

    private func spawn(allocation: PortAllocation) {
        let config = configProvider(allocation)
        let spec = GuardianLaunchBuilder.build(config)
        do {
            try launcher.prepareSymlinks(config: config, spec: spec)
            let spawned = try launcher.spawn(
                spec: spec,
                backendLogPath: backendLogPath
            ) { [weak self] pgid, _, normalCleanup in
                Task { @MainActor in
                    guard let self else { return }
                    let effects = self.machine.handleGuardianExit(
                        pgid: pgid,
                        normalCleanup: normalCleanup,
                        now: self.now()
                    )
                    self.state = self.machine.state
                    self.apply(effects)
                }
            }
            machine.recordSpawned(pid: spawned.pid, pgid: spawned.pgid)
            onSpawn?(spawned.pid)
            state = machine.state
        } catch {
            log("spawn failed: \(error)")
            let effects = machine.handleHealthProbe(.failed(reason: "\(error)"), now: now())
            state = machine.state
            apply(effects)
        }
    }

    private func scheduleProbe(after delay: TimeInterval) {
        scheduledTask?.cancel()
        scheduledTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int64(max(0.05, delay) * 1000)))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            guard let port = self.machine.currentAllocation?.serverPort else { return }
            let result = await LoopbackStatusProbe.probe(port: port)
            guard !Task.isCancelled else { return }
            let effects = self.machine.handleHealthProbe(result, now: self.now())
            self.state = self.machine.state
            self.apply(effects)
        }
    }

    private func scheduleRestart(after delay: TimeInterval) {
        scheduledTask?.cancel()
        scheduledTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int64(max(0.05, delay) * 1000)))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            do {
                let allocation = try self.portAllocator()
                let effects = self.machine.handleRestartTimerFired(portAllocation: allocation, now: self.now())
                self.state = self.machine.state
                self.apply(effects)
            } catch {
                self.log("Failed to pick ports for restart: \(error)")
                self.scheduleRestart(after: 1.0)
            }
        }
    }

    private func scheduleKillEscalation(pgid: pid_t, after delay: TimeInterval) {
        escalationTasks[pgid]?.cancel()
        let launcher = self.launcher
        escalationTasks[pgid] = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int64(max(0.05, delay) * 1000)))
            } catch {
                return
            }
            if Darwin.killpg(pgid, 0) == 0 {
                launcher.killGroup(pgid: pgid, signal: SIGKILL, mechanism: "guardian-exit-escalation")
            }
            await MainActor.run {
                _ = self?.escalationTasks.removeValue(forKey: pgid)
            }
        }
    }

    private func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    func logEvent(_ message: String) {
        log(message)
    }

    private func log(_ message: String) {
        Supervisor.appendLogLine(message, to: logFilePath)
    }

    private nonisolated static let logQueue = DispatchQueue(label: "com.sentineleye.supervisor-log", qos: .utility)

    nonisolated static func appendLogLine(_ message: String, to path: String?) {
        guard let path else { return }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] supervisor: \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        logQueue.sync {
            let dir = (path as NSString).deletingLastPathComponent
            if !dir.isEmpty {
                try? FileManager.default.createDirectory(
                    atPath: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: 0o700)]
                )
            }
            let fd = open(path, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let n = write(fd, base.advanced(by: written), rawBuf.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
        }
    }
}

/// Minimal anonymous loopback HTTP probe for `GET /api/status` built on `NWConnection`.
private enum LoopbackStatusProbe {
    static func probe(port: UInt16, timeoutSeconds: TimeInterval = 2.0) async -> HealthProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return .failed(reason: "invalid port \(port)")
        }

        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.sentineleye.health-probe.\(port)")
            let params = NWParameters.tcp
            params.preferNoProxies = true
            let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: params)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let state = ProbeCompletionState(continuation: continuation, connection: connection, timer: timer)

            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                state.finish(.failed(reason: "probe timeout"))
            }
            timer.resume()

            connection.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    let request = "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
                    guard let payload = request.data(using: .ascii) else {
                        state.finish(.failed(reason: "encoding error"))
                        return
                    }
                    connection.send(content: payload, completion: .contentProcessed { sendError in
                        if let sendError {
                            state.finish(.failed(reason: sendError.localizedDescription))
                            return
                        }
                        receiveAll(connection: connection, buffer: Data(), state: state)
                    })
                case let .failed(error):
                    state.finish(.failed(reason: error.localizedDescription))
                case .cancelled:
                    state.finish(.failed(reason: "cancelled"))
                default:
                    break
                }
            }

            connection.start(queue: queue)
        }
    }

    private static func receiveAll(
        connection: NWConnection,
        buffer: Data,
        state: ProbeCompletionState
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { chunk, _, isComplete, error in
            var accumulated = buffer
            if let chunk {
                accumulated.append(chunk)
            }
            if let error {
                state.finish(.failed(reason: error.localizedDescription))
                return
            }
            if isComplete || accumulated.count >= 65_536 {
                state.finish(parseHTTPResponse(accumulated))
                return
            }
            receiveAll(connection: connection, buffer: accumulated, state: state)
        }
    }

    private static func parseHTTPResponse(_ data: Data) -> HealthProbeResult {
        guard let headerRange = data.range(of: Data("\r\n\r\n".utf8)) else {
            return .failed(reason: "malformed HTTP response")
        }
        let headerData = data.subdata(in: 0..<headerRange.lowerBound)
        let bodyData = data.subdata(in: headerRange.upperBound..<data.count)
        guard let headerText = String(data: headerData, encoding: .isoLatin1),
              let statusLine = headerText.split(separator: "\r\n").first else {
            return .failed(reason: "missing status line")
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else {
            return .failed(reason: "unparseable status line")
        }
        guard code == 200 else {
            return .failed(reason: "http \(code)")
        }

        guard let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] else {
            return .failed(reason: "unparseable or truncated status JSON")
        }
        if let go2rtc = json["go2rtc"] as? Bool, !go2rtc {
            return .go2rtcDown
        }
        return .healthy
    }
}

private final class ProbeCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private let continuation: CheckedContinuation<HealthProbeResult, Never>
    private let connection: NWConnection
    private let timer: DispatchSourceTimer

    init(
        continuation: CheckedContinuation<HealthProbeResult, Never>,
        connection: NWConnection,
        timer: DispatchSourceTimer
    ) {
        self.continuation = continuation
        self.connection = connection
        self.timer = timer
    }

    func finish(_ result: HealthProbeResult) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()

        timer.cancel()
        connection.cancel()
        continuation.resume(returning: result)
    }
}
