import Darwin
import Foundation
import Network
import SentinelCore

/// Runtime coordinator for instance safety:
/// - exclusive `DataDirLock` (`flock` + `O_NOFOLLOW` + `0o600`),
/// - `(pid, startTime)` child-process record persistence and post-lock orphan sweep,
/// - anonymous loopback `NWConnection` foreign-backend probes (no high-level HTTP client APIs),
/// - 30 s periodic re-probe banner state,
/// - bounded `lsof -nP -iTCP:<port> -sTCP:LISTEN -Fpc` port-in-use inspection.
@MainActor
final class InstanceGuard: ObservableObject {
    @Published private(set) var isLaunchBlocked: Bool = false
    @Published private(set) var blockedFindings: [ForeignBackendFinding] = []
    @Published private(set) var startAnywayPolicy: StartAnywayPolicy?
    @Published private(set) var bannerActive: Bool = false
    @Published private(set) var bannerMessage: String = ""
    @Published private(set) var bannerFindings: [ForeignBackendFinding] = []
    @Published private(set) var lockError: InstanceLockError?

    let dataDirectory: URL
    let importSourceDirectory: URL?
    let lock: DataDirLock

    private let childrenStateFileName = ".app.children.json"
    private let maxChildrenFileBytes = 64 * 1024
    private let configuredBackendPorts: [UInt16]
    private let configuredGo2rtcPort: UInt16?
    private let ourRecorderHostProvider: () -> String?
    private let excludedPortsProvider: () -> Set<UInt16>
    private let logFilePath: String?
    private let onStopOwnBackend: (() -> Void)?

    private var machine = InstanceGuardStateMachine()
    private var groupRecordedAt: TimeInterval?
    /// Longer than guardian.py's own 8 s: an orphaned guardian first ends its group in an orderly way.
    nonisolated static let orphanTermGraceSeconds: TimeInterval = 10
    private static let groupRefreshSeconds: TimeInterval = 10
    private var periodicProbeTask: Task<Void, Never>?

    init(
        dataDirectory: URL,
        importSourceDirectory: URL? = nil,
        configuredBackendPorts: [UInt16] = InstanceGuardConstants.defaultForeignProbePorts,
        configuredGo2rtcPort: UInt16? = InstanceGuardConstants.defaultGo2rtcProbePort,
        ourRecorderHostProvider: @escaping () -> String? = { nil },
        excludedPortsProvider: @escaping () -> Set<UInt16> = { [] },
        logFilePath: String? = nil,
        onStopOwnBackend: (() -> Void)? = nil
    ) {
        self.dataDirectory = dataDirectory
        self.importSourceDirectory = importSourceDirectory
        self.lock = DataDirLock(dataDirectory: dataDirectory)
        self.configuredBackendPorts = configuredBackendPorts
        self.configuredGo2rtcPort = configuredGo2rtcPort
        self.ourRecorderHostProvider = ourRecorderHostProvider
        self.excludedPortsProvider = excludedPortsProvider
        self.logFilePath = logFilePath
        self.onStopOwnBackend = onStopOwnBackend
    }

    deinit {
        periodicProbeTask?.cancel()
    }

    var childrenStateURL: URL {
        dataDirectory.appendingPathComponent(childrenStateFileName)
    }

    /// Probes for foreign Sentinel Eye backends before touching the data directory.
    /// When a foreign backend is detected, launch is blocked with zero data-dir writes.
    func checkBeforeLaunch() async -> InstanceProbeDecision {
        let findings = await probeForeignBackends(excluding: excludedPortsProvider())
        let localMarker = hasRecorderAuthFailedMarker(in: dataDirectory)
        let importMarker = importSourceDirectory.map { hasRecorderAuthFailedMarker(in: $0) } ?? false

        let decision = machine.evaluateLaunch(
            findings: findings,
            ourRecorderHost: ourRecorderHostProvider(),
            recorderAuthFailedMarkerPresent: localMarker,
            importSourceAuthFailedMarkerPresent: importMarker
        )

        switch decision {
        case .allowStart:
            isLaunchBlocked = false
            blockedFindings = []
            startAnywayPolicy = nil
        case let .blockLaunch(blocked, policy):
            isLaunchBlocked = true
            blockedFindings = blocked
            startAnywayPolicy = policy
        }
        return decision
    }

    /// Attempts to confirm "Start anyway" after verifying the typed confirmation phrase
    /// and re-checking lockout marker files right before clearing the block.
    /// Logs the event without leaking any recorder host.
    @discardableResult
    func confirmStartAnyway(typedText: String) -> Bool {
        // Re-check lockout markers at confirmation time (TOCTOU protection).
        let localMarker = hasRecorderAuthFailedMarker(in: dataDirectory)
        let importMarker = importSourceDirectory.map { hasRecorderAuthFailedMarker(in: $0) } ?? false
        if localMarker || importMarker {
            startAnywayPolicy = .disabledRecorderLocked
            return false
        }

        guard let policy = startAnywayPolicy,
              InstanceGuardPolicy.canConfirmStartAnyway(policy: policy, typedText: typedText) else {
            return false
        }
        let message = InstanceGuardPolicy.startAnywayLogMessage(findings: blockedFindings)
        Supervisor.appendLogLine(message, to: logFilePath)
        isLaunchBlocked = false
        blockedFindings = []
        startAnywayPolicy = nil
        return true
    }

    /// Acquires the exclusive `DataDirLock` and sweeps any recorded orphaned processes.
    /// Never sweeps unless `lock.isHeld` is true.
    @discardableResult
    func acquireLockAndSweepOrphans() -> Result<OrphanSweepResult, InstanceLockError> {
        do {
            try lock.acquire()
            lockError = nil
        } catch {
            lockError = error
            return .failure(error)
        }

        let recorded: [ChildProcessIdentity]
        switch readRecordedChildren() {
        case .missing:
            return .success(OrphanSweepResult(killed: [], skipped: [], remainingRecords: []))
        case let .ok(records):
            // Never our own parent: it can't be an orphan of ours, and neither TERM nor KILL may reach it.
            recorded = deduplicateByPID(records).filter { $0.pid != getppid() }
        case let .error(reason):
            // Preserve the file instead of silently unlinking corrupt/unreadable state.
            Supervisor.appendLogLine("refusing to clear unreadable children state: \(reason)", to: logFilePath)
            return .success(OrphanSweepResult(killed: [], skipped: [], remainingRecords: []))
        }

        let selfPID = getpid()
        let recordedByPID = Dictionary(recorded.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let live = ProcessInspector.listLiveProcesses()
        do {
            let result = try OrphanSweeper.sweepOrphans(
                lock: lock,
                recorded: recorded,
                liveProcesses: live,
                selfPID: selfPID,
                kill: { pid, sig in
                    guard pid != selfPID, let expected = recordedByPID[pid] else {
                        return
                    }
                    // Re-verify startTime immediately before signaling to narrow PID-reuse TOCTOU.
                    guard let currentStart = ProcessInspector.startTime(for: pid),
                          abs(currentStart - expected.startTime) <= 0.001 else {
                        return
                    }
                    _ = Darwin.kill(pid, sig)
                }
            )
            // On record until `finishSweep` has seen them gone.
            writeRecordedChildren(result.killed + result.remainingRecords)
            if !result.killed.isEmpty {
                let pids = result.killed.map { String($0.pid) }.joined(separator: ", ")
                Supervisor.appendLogLine("stopping orphaned backend process(es): pid=\(pids)", to: logFilePath)
            }
            return .success(result)
        } catch {
            return .success(OrphanSweepResult(killed: [], skipped: recorded, remainingRecords: recorded))
        }
    }

    /// Waits for the processes the sweep sent TERM and kills the ones that ignore it (AC-106). What survives even that
    /// is returned and stays on record.
    func finishSweep(
        _ sweep: OrphanSweepResult,
        termGraceSeconds: TimeInterval = InstanceGuard.orphanTermGraceSeconds
    ) async -> [ChildProcessIdentity] {
        guard lock.isHeld, !sweep.killed.isEmpty else { return [] }
        let poll = 0.1
        let survivors = await OrphanSweeper.finishSweep(
            terminated: sweep.killed,
            termPolls: Int((termGraceSeconds / poll).rounded(.up)),
            killPolls: 20,
            startTimeOf: ProcessInspector.startTime(for:),
            kill: { pid, signal in
                Supervisor.appendLogLine("orphan pid=\(pid) ignored SIGTERM; killing it", to: logFilePath)
                _ = Darwin.kill(pid, signal)
            },
            pause: { try? await Task.sleep(for: .seconds(poll)) }
        )
        writeRecordedChildren(survivors)
        return survivors
    }

    /// Records the current guardian/backend process identity strictly while the lock is held.
    func recordChildProcess(pid: pid_t) {
        recordChildProcesses([pid])
    }

    /// Records everything running in the guardian's process group: the backend and go2rtc as well as the guardian, so
    /// the next launch can sweep them even if the guardian was killed too (AC-106).
    func recordProcessGroup(_ pgid: pid_t) {
        guard pgid > 0 else { return }
        recordChildProcesses(ProcessInspector.processGroupMembers(pgid))
    }

    /// For the health probe: go2rtc can be restarted at any time, so what was recorded at connect goes stale.
    func refreshProcessGroup(_ pgid: pid_t, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if let groupRecordedAt, now - groupRecordedAt < Self.groupRefreshSeconds { return }
        groupRecordedAt = now
        recordProcessGroup(pgid)
    }

    private func recordChildProcesses(_ pids: [pid_t]) {
        guard lock.isHeld else { return }
        let fresh = pids.filter { $0 > 0 }.compactMap { pid in
            ProcessInspector.startTime(for: pid).map { ChildProcessIdentity(pid: pid, startTime: $0) }
        }
        guard !fresh.isEmpty else { return }
        var existing: [ChildProcessIdentity] = []
        switch readRecordedChildren() {
        case let .ok(records):
            existing = records
        case .missing:
            break
        case let .error(reason):
            Supervisor.appendLogLine("overwriting unreadable children state: \(reason)", to: logFilePath)
        }
        // Processes that are gone need no sweep; keeping them would grow the file with every restart.
        let known = existing.filter { ProcessInspector.startTime(for: $0.pid) == $0.startTime }
        let records = known + fresh.filter { !known.contains($0) }
        if records != existing { writeRecordedChildren(records) }
    }

    func clearRecordedChildProcess(pid: pid_t) {
        guard lock.isHeld else { return }
        switch readRecordedChildren() {
        case let .ok(existing):
            writeRecordedChildren(existing.filter { $0.pid != pid })
        case .missing:
            break
        case let .error(reason):
            Supervisor.appendLogLine("not clearing pid=\(pid) due to unreadable children state: \(reason)", to: logFilePath)
        }
    }

    /// Drops records of processes that are gone, keeping any that survived a stop for the next launch to sweep.
    func clearExitedChildProcesses() {
        guard lock.isHeld, case let .ok(existing) = readRecordedChildren() else { return }
        writeRecordedChildren(existing.filter { ProcessInspector.startTime(for: $0.pid) == $0.startTime })
    }

    func releaseLock() {
        stopPeriodicProbing()
        lock.release()
    }

    // MARK: - Periodic Re-Probe

    func startPeriodicProbing() {
        stopPeriodicProbing()
        scheduleNextPeriodicProbe(after: InstanceGuardConstants.periodicProbeIntervalSeconds)
    }

    func stopPeriodicProbing() {
        periodicProbeTask?.cancel()
        periodicProbeTask = nil
    }

    func dismissBanner() {
        let effects = machine.dismissBanner(now: now())
        apply(effects)
    }

    func stopMyVideoEngine() {
        let effects = machine.stopMyVideoEngine(now: now())
        apply(effects)
    }

    private func scheduleNextPeriodicProbe(after interval: TimeInterval) {
        periodicProbeTask?.cancel()
        periodicProbeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int64(max(0.1, interval) * 1000)))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            let findings = await self.probeForeignBackends(excluding: self.excludedPortsProvider())
            guard !Task.isCancelled else { return }
            let effects = self.machine.handlePeriodicProbe(findings: findings, now: self.now())
            self.apply(effects)
        }
    }

    private func apply(_ effects: [PeriodicProbeEffect]) {
        for effect in effects {
            switch effect {
            case let .showBanner(findings, message):
                bannerFindings = findings
                bannerMessage = message
                bannerActive = true
            case .clearBanner:
                bannerFindings = []
                bannerMessage = ""
                bannerActive = false
            case let .scheduleNextProbe(after):
                scheduleNextPeriodicProbe(after: after)
            case .stopOwnBackend:
                onStopOwnBackend?()
            }
        }
    }

    // MARK: - Loopback Probes

    func probeForeignBackends(excluding excludedPorts: Set<UInt16>) async -> [ForeignBackendFinding] {
        var findings: [ForeignBackendFinding] = []

        let backendPorts = ForeignProbeClassifier.probePortsToCheck(
            configuredPorts: configuredBackendPorts,
            excludedPorts: excludedPorts
        )
        for port in backendPorts {
            if let response = await LoopbackHTTPProbe.get(port: port, path: "/api/status"),
               let finding = ForeignProbeClassifier.classifyBackendStatus(port: port, response: response) {
                findings.append(finding)
            }
        }

        if let go2rtcPort = configuredGo2rtcPort {
            let ports = ForeignProbeClassifier.probePortsToCheck(
                configuredPorts: [go2rtcPort],
                excludedPorts: excludedPorts
            )
            for port in ports {
                if let response = await LoopbackHTTPProbe.get(port: port, path: "/api/streams"),
                   let finding = ForeignProbeClassifier.classifyGo2rtcStreams(port: port, response: response) {
                    findings.append(finding)
                }
            }
        }

        return findings
    }

    // MARK: - Port-in-Use Inspection (AC-109)

    /// Invokes a bounded `lsof -nP -iTCP:<port> -sTCP:LISTEN -Fpc` command and formats the message.
    nonisolated static func inspectPortInUse(
        port: UInt16,
        timeoutSeconds: TimeInterval = 2.0
    ) -> (holders: [PortHolder], message: String) {
        let output = runLsof(port: port, timeoutSeconds: timeoutSeconds)
        let holders = PortInUseParser.parseLsofFpc(output)
        return (holders: holders, message: PortInUseParser.message(port: port, holders: holders))
    }

    private nonisolated static func runLsof(port: UInt16, timeoutSeconds: TimeInterval) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let maxBytes = 64 * 1024
        let stdoutBox = BoundedDataBox(limit: maxBytes)
        let stderrBox = BoundedDataBox(limit: maxBytes)
        let drainGroup = DispatchGroup()
        let semaphore = DispatchSemaphore(value: 0)

        process.terminationHandler = { _ in
            semaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return ""
        }

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            drainPipe(stdoutPipe.fileHandleForReading, into: stdoutBox)
            drainGroup.leave()
        }

        drainGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            drainPipe(stderrPipe.fileHandleForReading, into: stderrBox)
            drainGroup.leave()
        }

        let waitResult = semaphore.wait(timeout: .now() + timeoutSeconds)
        if waitResult == .timedOut {
            process.terminate()
            let graceResult = semaphore.wait(timeout: .now() + 0.5)
            if graceResult == .timedOut && process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = semaphore.wait(timeout: .now() + 0.5)
            }
            _ = drainGroup.wait(timeout: .now() + 0.25)
            return ""
        }

        _ = drainGroup.wait(timeout: .now() + 0.5)
        return String(data: stdoutBox.snapshot(), encoding: .utf8) ?? ""
    }

    private nonisolated static func drainPipe(_ handle: FileHandle, into box: BoundedDataBox) {
        let fd = handle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                box.append(buffer, count: n)
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    // MARK: - Marker & Child Record Persistence

    private func hasRecorderAuthFailedMarker(in directory: URL) -> Bool {
        let markerURL = directory.appendingPathComponent(InstanceGuardConstants.recorderLockMarkerName)
        var st = stat()
        // Use lstat so dangling symlinks fail closed (treated as present).
        return lstat(markerURL.path, &st) == 0
    }

    private enum ReadChildrenResult {
        case ok([ChildProcessIdentity])
        case missing
        case error(String)
    }

    private func readRecordedChildren() -> ReadChildrenResult {
        let path = childrenStateURL.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ENOENT {
                return .missing
            }
            return .error(String(cString: strerror(err)))
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            return .error(String(cString: strerror(errno)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .error("children state path is not a regular file")
        }
        guard st.st_size >= 0 && st.st_size <= off_t(maxChildrenFileBytes) else {
            return .error("children state file exceeds \(maxChildrenFileBytes) bytes")
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                if data.count + count > maxChildrenFileBytes {
                    return .error("children state read exceeded \(maxChildrenFileBytes) bytes")
                }
                data.append(buffer, count: count)
            } else if count == 0 {
                break
            } else if errno == EINTR || errno == EAGAIN {
                continue
            } else {
                return .error(String(cString: strerror(errno)))
            }
        }

        guard !data.isEmpty else {
            return .error("children state file is empty")
        }

        do {
            let decoded = try JSONDecoder().decode([ChildProcessIdentity].self, from: data)
            return .ok(decoded)
        } catch {
            return .error("children state JSON decode failed: \(error.localizedDescription)")
        }
    }

    private func writeRecordedChildren(_ records: [ChildProcessIdentity]) {
        guard lock.isHeld else { return }
        let path = childrenStateURL.path

        if records.isEmpty {
            _ = unlink(path)
            return
        }

        guard let data = try? JSONEncoder().encode(records) else { return }
        let tempPath = "\(path).tmp.\(getpid()).\(UUID().uuidString)"
        let fd = open(tempPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }

        var ok = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = write(fd, base.advanced(by: written), rawBuf.count - written)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    ok = false
                    break
                }
                written += n
            }
        }
        if ok && fchmod(fd, 0o600) != 0 {
            ok = false
        }
        close(fd)

        if ok {
            if rename(tempPath, path) != 0 {
                _ = unlink(tempPath)
            }
        } else {
            _ = unlink(tempPath)
        }
    }

    private func deduplicateByPID(_ records: [ChildProcessIdentity]) -> [ChildProcessIdentity] {
        var seen: Set<pid_t> = []
        var result: [ChildProcessIdentity] = []
        result.reserveCapacity(records.count)
        for record in records where seen.insert(record.pid).inserted {
            result.append(record)
        }
        return result
    }

    private func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}

private final class BoundedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()

    init(limit: Int) {
        self.limit = limit
    }

    func append(_ bytes: [UInt8], count: Int) {
        lock.lock()
        defer { lock.unlock() }
        let remaining = limit - data.count
        guard remaining > 0 else { return }
        data.append(bytes, count: min(count, remaining))
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

// MARK: - libproc / sysctl Process Inspection

private enum ProcessInspector {
    static func startTime(for pid: pid_t) -> TimeInterval? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let status = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard status == 0, size >= MemoryLayout<kinfo_proc>.size else {
            return nil
        }
        let tv = info.kp_proc.p_starttime
        return TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1_000_000.0
    }

    static func processGroupMembers(_ pgid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let count = proc_listpgrppids(pgid, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return count > 0 ? pids.prefix(Int(count)).filter { $0 > 0 } : []
    }

    static func listLiveProcesses() -> [ObservedProcess] {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [] }

        let capacity = Int(estimated) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        // Returns a number of pids, not of bytes (unlike proc_listpids).
        let actual = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard actual > 0 else { return [] }

        let count = min(Int(actual), capacity)
        var observed: [ObservedProcess] = []
        observed.reserveCapacity(count)

        for idx in 0..<count {
            let pid = pids[idx]
            guard pid > 0, let started = startTime(for: pid) else { continue }
            // Matching is strictly by (pid, startTime); skip per-PID proc_pidpath enumeration.
            observed.append(ObservedProcess(pid: pid, startTime: started, executablePath: ""))
        }
        return observed
    }
}

// MARK: - Anonymous Loopback NWConnection HTTP Probe

private enum LoopbackHTTPProbe {
    private static let maxBodyBytes = 1_048_576 // 1 MiB for /api/streams
    private static let maxHeaderBytes = 64 * 1024

    static func get(
        port: UInt16,
        path: String,
        timeoutSeconds: TimeInterval = 1.5
    ) async -> ForeignProbeResponse? {
        if let v4 = await getSingleHost(host: "127.0.0.1", port: port, path: path, timeoutSeconds: timeoutSeconds) {
            return v4
        }
        return await getSingleHost(host: "::1", port: port, path: path, timeoutSeconds: timeoutSeconds)
    }

    private static func getSingleHost(
        host: String,
        port: UInt16,
        path: String,
        timeoutSeconds: TimeInterval
    ) async -> ForeignProbeResponse? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return nil
        }

        let hostHeader = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"

        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "com.sentineleye.foreign-probe.\(port)")
            let params = NWParameters.tcp
            params.preferNoProxies = true
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let state = ForeignProbeCompletionState(continuation: continuation, connection: connection, timer: timer)

            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                state.finishWithBufferedOrNil()
            }
            timer.resume()

            connection.stateUpdateHandler = { connState in
                switch connState {
                case .ready:
                    let request = "GET \(path) HTTP/1.1\r\nHost: \(hostHeader)\r\nConnection: close\r\n\r\n"
                    guard let payload = request.data(using: .ascii) else {
                        state.finish(nil)
                        return
                    }
                    connection.send(content: payload, completion: .contentProcessed { sendError in
                        if sendError != nil {
                            state.finish(nil)
                            return
                        }
                        receiveLoop(connection: connection, state: state)
                    })
                case .waiting(.posix(.ECONNREFUSED)):
                    // Nobody listens there. Network.framework would wait for that to change, which would add the
                    // full timeout for each port and address family to every launch.
                    state.finish(nil)
                case .failed, .cancelled:
                    state.finishWithBufferedOrNil()
                default:
                    break
                }
            }

            connection.start(queue: queue)
        }
    }

    private static func receiveLoop(
        connection: NWConnection,
        state: ForeignProbeCompletionState
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { chunk, _, isComplete, error in
            if let chunk, !chunk.isEmpty {
                state.append(chunk)
            }

            if let completeResponse = parseHTTPResponseIfComplete(state.bufferedData(), isEOF: isComplete || error != nil) {
                state.finish(completeResponse)
                return
            }

            if error != nil || isComplete || state.bufferedCount() >= maxHeaderBytes + maxBodyBytes {
                state.finishWithBufferedOrNil()
                return
            }

            receiveLoop(connection: connection, state: state)
        }
    }

    fileprivate static func parseHTTPResponseIfComplete(_ data: Data, isEOF: Bool) -> ForeignProbeResponse? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: delimiter) else {
            return nil
        }
        guard headerRange.lowerBound <= maxHeaderBytes else {
            return nil
        }

        let headerData = data.subdata(in: 0..<headerRange.lowerBound)
        let rawBody = data.subdata(in: headerRange.upperBound..<data.count)
        guard let headerText = String(data: headerData, encoding: .isoLatin1) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            return nil
        }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, let statusCode = Int(parts[1]) else {
            return nil
        }

        var wwwAuthValues: [String] = []
        var contentLength: Int?
        var isChunked = false

        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "www-authenticate":
                if !value.isEmpty {
                    wwwAuthValues.append(value)
                }
            case "content-length":
                if let parsed = Int(value), parsed >= 0 {
                    contentLength = min(parsed, maxBodyBytes)
                }
            case "transfer-encoding":
                if value.lowercased().contains("chunked") {
                    isChunked = true
                }
            default:
                break
            }
        }

        let wwwAuth = wwwAuthValues.isEmpty ? nil : wwwAuthValues.joined(separator: ", ")

        if isChunked {
            guard let decoded = decodeChunkedBodyIfComplete(rawBody, maxBytes: maxBodyBytes) else {
                return nil
            }
            return ForeignProbeResponse(statusCode: statusCode, body: decoded, wwwAuthenticate: wwwAuth)
        }

        if let contentLength {
            guard rawBody.count >= contentLength else {
                return isEOF ? ForeignProbeResponse(statusCode: statusCode, body: rawBody, wwwAuthenticate: wwwAuth) : nil
            }
            let sliced = rawBody.prefix(contentLength)
            return ForeignProbeResponse(statusCode: statusCode, body: Data(sliced), wwwAuthenticate: wwwAuth)
        }

        if isEOF || rawBody.count >= maxBodyBytes {
            let sliced = rawBody.prefix(maxBodyBytes)
            return ForeignProbeResponse(statusCode: statusCode, body: Data(sliced), wwwAuthenticate: wwwAuth)
        }

        return nil
    }

    private static func decodeChunkedBodyIfComplete(_ data: Data, maxBytes: Int) -> Data? {
        var result = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)

        while true {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex) else {
                return nil
            }
            let sizeLineData = data.subdata(in: index..<lineEnd.lowerBound)
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                return nil
            }
            let sizeToken = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            guard let chunkSize = Int(sizeToken.trimmingCharacters(in: .whitespaces), radix: 16), chunkSize >= 0 else {
                return nil
            }

            index = lineEnd.upperBound
            if chunkSize == 0 {
                // Ensure terminating CRLF (with optional trailers) has arrived.
                guard let _ = data.range(of: crlf, in: index..<data.endIndex) else {
                    if data.distance(from: index, to: data.endIndex) >= 2 {
                        return result
                    }
                    return nil
                }
                return result
            }

            guard data.distance(from: index, to: data.endIndex) >= chunkSize + 2 else {
                return nil
            }
            let chunkEnd = data.index(index, offsetBy: chunkSize)
            if result.count < maxBytes {
                let remaining = maxBytes - result.count
                let take = min(chunkSize, remaining)
                result.append(contentsOf: data[index..<data.index(index, offsetBy: take)])
            }
            index = data.index(chunkEnd, offsetBy: 2)
        }
    }
}

private final class ForeignProbeCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var buffer = Data()
    private let continuation: CheckedContinuation<ForeignProbeResponse?, Never>
    private let connection: NWConnection
    private let timer: DispatchSourceTimer

    init(
        continuation: CheckedContinuation<ForeignProbeResponse?, Never>,
        connection: NWConnection,
        timer: DispatchSourceTimer
    ) {
        self.continuation = continuation
        self.connection = connection
        self.timer = timer
    }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        if !finished {
            buffer.append(chunk)
        }
    }

    func bufferedData() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    func bufferedCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return buffer.count
    }

    func finishWithBufferedOrNil() {
        let snapshot = bufferedData()
        let parsed = LoopbackHTTPProbe.parseHTTPResponseIfComplete(snapshot, isEOF: true)
        finish(parsed)
    }

    func finish(_ response: ForeignProbeResponse?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()

        timer.cancel()
        connection.cancel()
        continuation.resume(returning: response)
    }
}
