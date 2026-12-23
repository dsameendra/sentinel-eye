import Darwin
import Foundation

public enum InstanceGuardConstants {
    public static let lockFileName: String = ".app.lock"
    public static let recorderLockMarkerName: String = "recorder_auth_failed.json"
    public static let defaultForeignProbePorts: [UInt16] = [8007]
    public static let defaultGo2rtcProbePort: UInt16 = 1984
    public static let periodicProbeIntervalSeconds: TimeInterval = 30
    public static let startAnywayConfirmationPhrase: String = "LOCK MY RECORDER"
}

public enum InstanceLockError: Error, Equatable, Sendable {
    case alreadyRunning(lockPath: String)
    case ioError(path: String, message: String)
}

/// Exclusive advisory `flock` lock over `<dataDirectory>/.app.lock`.
///
/// Always opens with `O_NOFOLLOW` and `0o600` permissions so symlinks are never
/// followed and the lock file is private to the current user.
public final class DataDirLock: @unchecked Sendable {
    public let lockURL: URL

    private let stateLock = NSLock()
    private var fd: Int32 = -1

    public var isHeld: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return fd >= 0
    }

    public init(dataDirectory: URL) {
        self.lockURL = dataDirectory.appendingPathComponent(InstanceGuardConstants.lockFileName)
    }

    deinit {
        release()
    }

    public func acquire() throws(InstanceLockError) {
        stateLock.lock()
        defer { stateLock.unlock() }

        if fd >= 0 {
            return
        }

        let path = lockURL.path
        let fileDescriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fileDescriptor >= 0 else {
            throw .ioError(path: path, message: String(cString: strerror(errno)))
        }

        var st = stat()
        guard fstat(fileDescriptor, &st) == 0 else {
            let errMessage = String(cString: strerror(errno))
            close(fileDescriptor)
            throw .ioError(path: path, message: errMessage)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            close(fileDescriptor)
            throw .ioError(path: path, message: "Lock path is not a regular file")
        }

        // Enforce 0o600 in case process umask or a pre-existing file had broader bits.
        if (st.st_mode & 0o777) != 0o600 {
            guard fchmod(fileDescriptor, 0o600) == 0 else {
                let errMessage = String(cString: strerror(errno))
                close(fileDescriptor)
                throw .ioError(path: path, message: errMessage)
            }
        }

        if flock(fileDescriptor, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fileDescriptor)
            if err == EWOULDBLOCK || err == EAGAIN {
                throw .alreadyRunning(lockPath: path)
            }
            throw .ioError(path: path, message: String(cString: strerror(err)))
        }

        fd = fileDescriptor
    }

    public func release() {
        stateLock.lock()
        let fileDescriptor = fd
        fd = -1
        stateLock.unlock()

        if fileDescriptor >= 0 {
            _ = flock(fileDescriptor, LOCK_UN)
            close(fileDescriptor)
        }
    }
}

public struct ChildProcessIdentity: Equatable, Sendable, Codable {
    public let pid: pid_t
    public let startTime: TimeInterval

    public init(pid: pid_t, startTime: TimeInterval) {
        self.pid = pid
        self.startTime = startTime
    }
}

public struct ObservedProcess: Equatable, Sendable {
    public let pid: pid_t
    public let startTime: TimeInterval
    public let executablePath: String

    public init(pid: pid_t, startTime: TimeInterval, executablePath: String) {
        self.pid = pid
        self.startTime = startTime
        self.executablePath = executablePath
    }
}

public enum OrphanSweepError: Error, Equatable, Sendable {
    case lockNotHeld
}

public struct OrphanSweepResult: Equatable, Sendable {
    public let killed: [ChildProcessIdentity]
    public let skipped: [ChildProcessIdentity]
    public let remainingRecords: [ChildProcessIdentity]

    public init(
        killed: [ChildProcessIdentity],
        skipped: [ChildProcessIdentity],
        remainingRecords: [ChildProcessIdentity]
    ) {
        self.killed = killed
        self.skipped = skipped
        self.remainingRecords = remainingRecords
    }
}

public enum OrphanSweeper {
    fileprivate static let startTimeToleranceSeconds: TimeInterval = 0.001

    /// Sweeps recorded child processes strictly after `DataDirLock` is held.
    ///
    /// Matching is done purely by `(pid, startTime)` so moved/translocated app
    /// bundle paths still match while PID reuse is safely skipped.
    public static func sweepOrphans(
        lock: DataDirLock,
        recorded: [ChildProcessIdentity],
        liveProcesses: [ObservedProcess],
        selfPID: pid_t = getpid(),
        kill: (pid_t, Int32) -> Void
    ) throws(OrphanSweepError) -> OrphanSweepResult {
        guard lock.isHeld else {
            throw .lockNotHeld
        }

        var liveByPID: [pid_t: ObservedProcess] = [:]
        liveByPID.reserveCapacity(liveProcesses.count)
        for proc in liveProcesses {
            liveByPID[proc.pid] = proc
        }

        var killed: [ChildProcessIdentity] = []
        var skipped: [ChildProcessIdentity] = []

        for record in recorded {
            guard record.pid > 0, record.pid != selfPID else {
                skipped.append(record)
                continue
            }

            guard let live = liveByPID[record.pid] else {
                continue
            }

            if abs(live.startTime - record.startTime) <= startTimeToleranceSeconds {
                kill(record.pid, SIGTERM)
                killed.append(record)
            } else {
                skipped.append(record)
            }
        }

        return OrphanSweepResult(
            killed: killed,
            skipped: skipped,
            remainingRecords: []
        )
    }
}

extension OrphanSweeper {
    /// Second half of the sweep (AC-106): waits for the processes that got TERM and kills the ones that ignore it.
    /// Pid and start time are read again right before each signal, so a reused pid is never hit.
    /// Returns what is still running after that.
    public static func finishSweep(
        terminated: [ChildProcessIdentity],
        termPolls: Int,
        killPolls: Int,
        isolation: isolated (any Actor)? = #isolation,
        startTimeOf: (pid_t) -> TimeInterval?,
        kill: (pid_t, Int32) -> Void,
        pause: () async -> Void
    ) async -> [ChildProcessIdentity] {
        func running(_ records: [ChildProcessIdentity]) -> [ChildProcessIdentity] {
            records.filter { record in
                startTimeOf(record.pid).map { abs($0 - record.startTime) <= startTimeToleranceSeconds } ?? false
            }
        }

        var left = running(terminated)
        for (polls, signal) in [(termPolls, SIGKILL), (killPolls, nil)] as [(Int, Int32?)] {
            for _ in 0 ..< polls where !left.isEmpty {
                await pause()
                left = running(left)
            }
            if let signal {
                for record in left { kill(record.pid, signal) }
            }
        }
        return left
    }
}

public enum ForeignBackendKind: Equatable, Sendable {
    case backendStatus
    case go2rtcAPI
}

public struct ForeignBackendFinding: Equatable, Sendable {
    public let port: UInt16
    public let kind: ForeignBackendKind
    public let recorderHost: String?

    public init(port: UInt16, kind: ForeignBackendKind, recorderHost: String? = nil) {
        self.port = port
        self.kind = kind
        self.recorderHost = recorderHost
    }
}

public struct ForeignProbeResponse: Equatable, Sendable {
    public let statusCode: Int
    public let body: Data
    public let wwwAuthenticate: String?

    public init(statusCode: Int, body: Data, wwwAuthenticate: String? = nil) {
        self.statusCode = statusCode
        self.body = body
        self.wwwAuthenticate = wwwAuthenticate
    }
}

public enum ForeignProbeClassifier {
    public static func classifyBackendStatus(port: UInt16, response: ForeignProbeResponse) -> ForeignBackendFinding? {
        guard response.statusCode == 200 else {
            return nil
        }
        guard let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] else {
            return nil
        }
        guard json["go2rtc"] is Bool else {
            return nil
        }

        var recorderHost: String?
        if let recorder = json["recorder"] as? [String: Any],
           let host = recorder["host"] as? String {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                recorderHost = trimmed
            }
        }

        return ForeignBackendFinding(port: port, kind: .backendStatus, recorderHost: recorderHost)
    }

    public static func classifyGo2rtcStreams(port: UInt16, response: ForeignProbeResponse) -> ForeignBackendFinding? {
        if response.statusCode == 401 {
            guard let wwwAuth = response.wwwAuthenticate?.lowercased(),
                  wwwAuth.contains("basic"),
                  wwwAuth.contains(#"realm="go2rtc""#) else {
                return nil
            }
            return ForeignBackendFinding(port: port, kind: .go2rtcAPI, recorderHost: nil)
        }

        guard response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] else {
            return nil
        }

        let looksLikeStreamsMap = !json.isEmpty && json.values.contains { value in
            guard let entry = value as? [String: Any] else { return false }
            return entry["producers"] != nil || entry["consumers"] != nil
        }
        guard looksLikeStreamsMap else {
            return nil
        }

        return ForeignBackendFinding(port: port, kind: .go2rtcAPI, recorderHost: nil)
    }

    public static func probePortsToCheck(
        configuredPorts: [UInt16],
        excludedPorts: Set<UInt16>
    ) -> [UInt16] {
        var seen: Set<UInt16> = []
        var result: [UInt16] = []
        result.reserveCapacity(configuredPorts.count)
        for port in configuredPorts where !excludedPorts.contains(port) && seen.insert(port).inserted {
            result.append(port)
        }
        return result
    }
}

public enum StartAnywayPolicy: Equatable, Sendable {
    case allowedWithTypedConfirmation(requiredPhrase: String)
    case disabledSameRecorderHost(host: String)
    case disabledRecorderLocked
}

public enum InstanceGuardPolicy {
    public static func startAnywayPolicy(
        findings: [ForeignBackendFinding],
        ourRecorderHost: String?,
        recorderAuthFailedMarkerPresent: Bool,
        importSourceAuthFailedMarkerPresent: Bool = false
    ) -> StartAnywayPolicy {
        if recorderAuthFailedMarkerPresent || importSourceAuthFailedMarkerPresent {
            return .disabledRecorderLocked
        }

        if let normalizedOurs = normalizeHost(ourRecorderHost) {
            for finding in findings {
                if let foreignHost = finding.recorderHost,
                   let normalizedForeign = normalizeHost(foreignHost),
                   normalizedForeign == normalizedOurs {
                    return .disabledSameRecorderHost(host: foreignHost)
                }
            }
        }

        return .allowedWithTypedConfirmation(requiredPhrase: InstanceGuardConstants.startAnywayConfirmationPhrase)
    }

    public static func canConfirmStartAnyway(
        policy: StartAnywayPolicy,
        typedText: String
    ) -> Bool {
        guard case let .allowedWithTypedConfirmation(requiredPhrase) = policy else {
            return false
        }
        return typedText == requiredPhrase
    }

    public static func startAnywayLogMessage(findings: [ForeignBackendFinding]) -> String {
        let ports = findings.map { String($0.port) }.joined(separator: ", ")
        return "User confirmed Start anyway despite foreign backend detected on port(s): \(ports)"
    }

    private static func normalizeHost(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return nil }

        // Strip URL scheme (e.g. "http://", "https://").
        if let schemeRange = value.range(of: "://") {
            value = String(value[schemeRange.upperBound...])
        }

        // Strip path, query, and fragment.
        if let cut = value.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            value = String(value[..<cut])
        }

        // Strip optional userinfo ("user:pass@").
        if let at = value.lastIndex(of: "@") {
            value = String(value[value.index(after: at)...])
        }

        // Handle bracketed IPv6 literals ("[::1]:8007" or "[::1]").
        if value.hasPrefix("[") {
            if let closeBracket = value.firstIndex(of: "]") {
                value = String(value[value.index(after: value.startIndex)..<closeBracket])
            } else {
                value.removeFirst()
            }
        } else {
            // Strip ":port" when there is exactly one colon (not a bare IPv6 literal).
            let colonCount = value.filter { $0 == ":" }.count
            if colonCount == 1, let colon = value.firstIndex(of: ":") {
                let portPart = value[value.index(after: colon)...]
                if !portPart.isEmpty && portPart.allSatisfy(\.isNumber) {
                    value = String(value[..<colon])
                }
            }
        }

        // Strip IPv6 zone identifier if present.
        if let percent = value.firstIndex(of: "%") {
            value = String(value[..<percent])
        }

        while value.hasSuffix(".") {
            value.removeLast()
        }

        guard !value.isEmpty else { return nil }
        return canonicalizeIPAddress(value) ?? value
    }

    private static func canonicalizeIPAddress(_ host: String) -> String? {
        // IPv4 canonicalization.
        var v4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &v4, &buf, socklen_t(buf.count)) != nil {
                return buf.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return nil }
                    return String(cString: base)
                }
            }
        }

        // IPv6 canonicalization (also collapse IPv4-mapped IPv6 ::ffff:a.b.c.d -> a.b.c.d).
        var v6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            let isV4Mapped = bytes.count == 16
                && bytes[0..<10].allSatisfy({ $0 == 0 })
                && bytes[10] == 0xff
                && bytes[11] == 0xff
            if isV4Mapped {
                var mappedV4 = in_addr()
                withUnsafeMutableBytes(of: &mappedV4) { dst in
                    dst.copyBytes(from: bytes[12..<16])
                }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &mappedV4, &buf, socklen_t(buf.count)) != nil {
                    return buf.withUnsafeBufferPointer { ptr in
                        guard let base = ptr.baseAddress else { return nil }
                        return String(cString: base)
                    }
                }
            }

            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &v6, &buf, socklen_t(buf.count)) != nil {
                return buf.withUnsafeBufferPointer { ptr in
                    guard let base = ptr.baseAddress else { return nil }
                    return String(cString: base).lowercased()
                }
            }
        }

        return nil
    }
}

public enum InstanceProbeDecision: Equatable, Sendable {
    case allowStart
    case blockLaunch(findings: [ForeignBackendFinding], startAnyway: StartAnywayPolicy)
}

public enum PeriodicProbeEffect: Equatable, Sendable {
    case showBanner(findings: [ForeignBackendFinding], message: String)
    case clearBanner
    case scheduleNextProbe(after: TimeInterval)
    case stopOwnBackend
}

public struct InstanceGuardStateMachine: Sendable {
    public private(set) var bannerActive: Bool = false
    public private(set) var lastFindings: [ForeignBackendFinding] = []

    public init() {}

    public mutating func evaluateLaunch(
        findings: [ForeignBackendFinding],
        ourRecorderHost: String?,
        recorderAuthFailedMarkerPresent: Bool,
        importSourceAuthFailedMarkerPresent: Bool = false
    ) -> InstanceProbeDecision {
        guard !findings.isEmpty else {
            bannerActive = false
            lastFindings = []
            return .allowStart
        }

        lastFindings = findings
        let policy = InstanceGuardPolicy.startAnywayPolicy(
            findings: findings,
            ourRecorderHost: ourRecorderHost,
            recorderAuthFailedMarkerPresent: recorderAuthFailedMarkerPresent,
            importSourceAuthFailedMarkerPresent: importSourceAuthFailedMarkerPresent
        )
        return .blockLaunch(findings: findings, startAnyway: policy)
    }

    public mutating func handlePeriodicProbe(
        findings: [ForeignBackendFinding],
        now: TimeInterval
    ) -> [PeriodicProbeEffect] {
        _ = now
        lastFindings = findings

        guard !findings.isEmpty else {
            bannerActive = false
            return [
                .clearBanner,
                .scheduleNextProbe(after: InstanceGuardConstants.periodicProbeIntervalSeconds),
            ]
        }

        bannerActive = true
        let ports = findings.map { String($0.port) }.joined(separator: ", ")
        let message = "Another Sentinel Eye backend was detected on port \(ports). Stop your video engine to avoid locking your recorder."
        return [
            .showBanner(findings: findings, message: message),
            .scheduleNextProbe(after: InstanceGuardConstants.periodicProbeIntervalSeconds),
        ]
    }

    public mutating func dismissBanner(now: TimeInterval) -> [PeriodicProbeEffect] {
        _ = now
        bannerActive = false
        return [.scheduleNextProbe(after: InstanceGuardConstants.periodicProbeIntervalSeconds)]
    }

    public mutating func stopMyVideoEngine(now: TimeInterval) -> [PeriodicProbeEffect] {
        _ = now
        return [.stopOwnBackend]
    }
}

public struct PortHolder: Equatable, Sendable {
    public let pid: pid_t
    public let command: String

    public init(pid: pid_t, command: String) {
        self.pid = pid
        self.command = command
    }
}

public enum PortInUseParser {
    private struct HolderKey: Hashable {
        let pid: pid_t
        let command: String
    }

    public static func parseLsofFpc(_ output: String) -> [PortHolder] {
        var holders: [PortHolder] = []
        var seen: Set<HolderKey> = []
        var currentPID: pid_t?
        var currentCommand: String?

        func flush() {
            if let pid = currentPID, pid > 0, let command = currentCommand, !command.isEmpty {
                let key = HolderKey(pid: pid, command: command)
                if seen.insert(key).inserted {
                    holders.append(PortHolder(pid: pid, command: command))
                }
            }
            currentPID = nil
            currentCommand = nil
        }

        for rawLine in output.split(whereSeparator: \.isNewline) {
            guard let prefix = rawLine.first else { continue }
            let value = String(rawLine.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            switch prefix {
            case "p":
                flush()
                currentPID = pid_t(value)
            case "c":
                if !value.isEmpty {
                    currentCommand = value
                }
            default:
                break
            }
        }
        flush()
        return holders
    }

    public static func message(port: UInt16, holders: [PortHolder]) -> String {
        guard !holders.isEmpty else {
            return "Port \(port) is in use by another process"
        }
        let summary = holders.map { "\($0.command) (pid \($0.pid))" }.joined(separator: ", ")
        return "Port \(port) is in use by \(summary)"
    }
}
