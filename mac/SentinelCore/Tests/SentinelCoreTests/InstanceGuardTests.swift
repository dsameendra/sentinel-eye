// U-25 / AC-106, AC-107, AC-108, AC-109, AC-130, SEC-c, M-004, M-017, M-025:
// Instance safety (pure SentinelCore foundation logic).
//
// Expected public Swift API in SentinelCore (pure Foundation/Darwin, no AppKit/SwiftUI,
// no system HTTP/browser networking APIs, no process-wide env mutation):
//
//   public enum InstanceGuardConstants {
//       public static let lockFileName: String             // ".app.lock"
//       public static let recorderLockMarkerName: String   // "recorder_auth_failed.json"
//       public static let defaultForeignProbePorts: [UInt16] // [8007]
//       public static let defaultGo2rtcProbePort: UInt16   // 1984
//       public static let periodicProbeIntervalSeconds: TimeInterval // 30
//       public static let startAnywayConfirmationPhrase: String // "LOCK MY RECORDER"
//   }
//
//   public enum InstanceLockError: Error, Equatable, Sendable {
//       case alreadyRunning(lockPath: String)
//       case ioError(path: String, message: String)
//   }
//
//   public final class DataDirLock: @unchecked Sendable {
//       public let lockURL: URL
//       public var isHeld: Bool { get }
//       public init(dataDirectory: URL)
//       public func acquire() throws(InstanceLockError)
//       public func release()
//   }
//
//   public struct ChildProcessIdentity: Equatable, Sendable, Codable {
//       public let pid: pid_t
//       public let startTime: TimeInterval
//       public init(pid: pid_t, startTime: TimeInterval)
//   }
//
//   public struct ObservedProcess: Equatable, Sendable {
//       public let pid: pid_t
//       public let startTime: TimeInterval
//       public let executablePath: String
//       public init(pid: pid_t, startTime: TimeInterval, executablePath: String)
//   }
//
//   public enum OrphanSweepError: Error, Equatable, Sendable {
//       case lockNotHeld
//   }
//
//   public struct OrphanSweepResult: Equatable, Sendable {
//       public let killed: [ChildProcessIdentity]
//       public let skipped: [ChildProcessIdentity]
//       public let remainingRecords: [ChildProcessIdentity]
//       public init(
//           killed: [ChildProcessIdentity],
//           skipped: [ChildProcessIdentity],
//           remainingRecords: [ChildProcessIdentity]
//       )
//   }
//
//   public enum OrphanSweeper {
//       public static func sweepOrphans(
//           lock: DataDirLock,
//           recorded: [ChildProcessIdentity],
//           liveProcesses: [ObservedProcess],
//           selfPID: pid_t = getpid(),
//           kill: (pid_t, Int32) -> Void
//       ) throws(OrphanSweepError) -> OrphanSweepResult
//   }
//
//   public enum ForeignBackendKind: Equatable, Sendable {
//       case backendStatus
//       case go2rtcAPI
//   }
//
//   public struct ForeignBackendFinding: Equatable, Sendable {
//       public let port: UInt16
//       public let kind: ForeignBackendKind
//       public let recorderHost: String?
//       public init(port: UInt16, kind: ForeignBackendKind, recorderHost: String? = nil)
//   }
//
//   public struct ForeignProbeResponse: Equatable, Sendable {
//       public let statusCode: Int
//       public let body: Data
//       public let wwwAuthenticate: String?
//       public init(statusCode: Int, body: Data, wwwAuthenticate: String? = nil)
//   }
//
//   public enum ForeignProbeClassifier {
//       public static func classifyBackendStatus(port: UInt16, response: ForeignProbeResponse) -> ForeignBackendFinding?
//       public static func classifyGo2rtcStreams(port: UInt16, response: ForeignProbeResponse) -> ForeignBackendFinding?
//       public static func probePortsToCheck(
//           configuredPorts: [UInt16],
//           excludedPorts: Set<UInt16>
//       ) -> [UInt16]
//   }
//
//   public enum StartAnywayPolicy: Equatable, Sendable {
//       case allowedWithTypedConfirmation(requiredPhrase: String)
//       case disabledSameRecorderHost(host: String)
//       case disabledRecorderLocked
//   }
//
//   public enum InstanceGuardPolicy {
//       public static func startAnywayPolicy(
//           findings: [ForeignBackendFinding],
//           ourRecorderHost: String?,
//           recorderAuthFailedMarkerPresent: Bool,
//           importSourceAuthFailedMarkerPresent: Bool = false
//       ) -> StartAnywayPolicy
//
//       public static func canConfirmStartAnyway(
//           policy: StartAnywayPolicy,
//           typedText: String
//       ) -> Bool
//
//       public static func startAnywayLogMessage(findings: [ForeignBackendFinding]) -> String
//   }
//
//   public enum InstanceProbeDecision: Equatable, Sendable {
//       case allowStart
//       case blockLaunch(findings: [ForeignBackendFinding], startAnyway: StartAnywayPolicy)
//   }
//
//   public enum PeriodicProbeEffect: Equatable, Sendable {
//       case showBanner(findings: [ForeignBackendFinding], message: String)
//       case clearBanner
//       case scheduleNextProbe(after: TimeInterval)
//       case stopOwnBackend
//   }
//
//   public struct InstanceGuardStateMachine: Sendable {
//       public private(set) var bannerActive: Bool
//       public private(set) var lastFindings: [ForeignBackendFinding]
//       public init()
//
//       public mutating func evaluateLaunch(
//           findings: [ForeignBackendFinding],
//           ourRecorderHost: String?,
//           recorderAuthFailedMarkerPresent: Bool,
//           importSourceAuthFailedMarkerPresent: Bool = false
//       ) -> InstanceProbeDecision
//
//       public mutating func handlePeriodicProbe(
//           findings: [ForeignBackendFinding],
//           now: TimeInterval
//       ) -> [PeriodicProbeEffect]
//
//       public mutating func dismissBanner(now: TimeInterval) -> [PeriodicProbeEffect]
//       public mutating func stopMyVideoEngine(now: TimeInterval) -> [PeriodicProbeEffect]
//   }
//
//   public struct PortHolder: Equatable, Sendable {
//       public let pid: pid_t
//       public let command: String
//       public init(pid: pid_t, command: String)
//   }
//
//   public enum PortInUseParser {
//       public static func parseLsofFpc(_ output: String) -> [PortHolder]
//       public static func message(port: UInt16, holders: [PortHolder]) -> String
//   }

import Darwin
import Foundation
import Testing

@testable import SentinelCore

private func makeScratchDir(prefix: String = "sentinel-u25-tests") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: NSNumber(value: 0o700)]
    )
    return dir
}

private func snapshotDirectoryEntries(at dir: URL) throws -> Set<String> {
    let fm = FileManager.default
    let contents = try fm.contentsOfDirectory(atPath: dir.path)
    return Set(contents)
}

@Suite("InstanceGuard constants (SEC-c, AC-106..AC-109, AC-130)")
struct InstanceGuardConstantsTests {
    @Test("matches SPEC constants exactly")
    func constantsMatchSpec() {
        #expect(InstanceGuardConstants.lockFileName == ".app.lock")
        #expect(InstanceGuardConstants.recorderLockMarkerName == "recorder_auth_failed.json")
        #expect(InstanceGuardConstants.defaultForeignProbePorts == [8007])
        #expect(InstanceGuardConstants.defaultGo2rtcProbePort == 1984)
        #expect(InstanceGuardConstants.periodicProbeIntervalSeconds == 30)
        #expect(InstanceGuardConstants.startAnywayConfirmationPhrase == "LOCK MY RECORDER")
    }
}

@Suite("DataDirLock flock (AC-107, M-025)")
struct DataDirLockTests {
    @Test("acquire succeeds once and creates 0o600 .app.lock")
    func acquireCreatesPrivateLockFile() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = DataDirLock(dataDirectory: dir)
        #expect(!lock.isHeld)

        try lock.acquire()
        defer { lock.release() }

        #expect(lock.isHeld)
        let lockPath = dir.appendingPathComponent(".app.lock").path
        #expect(lock.lockURL.path == lockPath)

        var st = stat()
        #expect(lstat(lockPath, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFREG)
        #expect((st.st_mode & 0o777) == 0o600)
    }

    @Test("second concurrent acquire fails with alreadyRunning")
    func secondConcurrentAcquireFails() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = DataDirLock(dataDirectory: dir)
        try first.acquire()
        defer { first.release() }

        let second = DataDirLock(dataDirectory: dir)
        let expectedPath = dir.appendingPathComponent(".app.lock").path
        #expect(throws: InstanceLockError.alreadyRunning(lockPath: expectedPath)) {
            try second.acquire()
        }
        #expect(!second.isHeld)
        #expect(first.isHeld)
    }

    @Test("releasing lock allows immediate re-acquire")
    func releaseAllowsReacquire() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = DataDirLock(dataDirectory: dir)
        try first.acquire()
        first.release()
        #expect(!first.isHeld)

        let second = DataDirLock(dataDirectory: dir)
        try second.acquire()
        defer { second.release() }
        #expect(second.isHeld)
    }
}

@Suite("OrphanSweeper (AC-106, M-017)")
struct OrphanSweeperTests {
    @Test("MUST refuse and issue zero kills when lock is not held")
    func refusesWhenLockNotHeld() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let unlocked = DataDirLock(dataDirectory: dir)
        #expect(!unlocked.isHeld)

        let recorded = [ChildProcessIdentity(pid: 4242, startTime: 1_700_000_100)]
        let live = [
            ObservedProcess(
                pid: 4242,
                startTime: 1_700_000_100,
                executablePath: "/Applications/SentinelEye.app/Contents/Resources/bin/go2rtc"
            ),
        ]

        var killCalls: [(pid_t, Int32)] = []
        #expect(throws: OrphanSweepError.lockNotHeld) {
            _ = try OrphanSweeper.sweepOrphans(
                lock: unlocked,
                recorded: recorded,
                liveProcesses: live,
                selfPID: 9999,
                kill: { pid, sig in killCalls.append((pid, sig)) }
            )
        }
        #expect(killCalls.isEmpty)
    }

    @Test("second instance failing flock cannot sweep first instance's orphans")
    func secondInstanceCannotSweep() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let holder = DataDirLock(dataDirectory: dir)
        try holder.acquire()
        defer { holder.release() }

        let challenger = DataDirLock(dataDirectory: dir)
        do {
            try challenger.acquire()
            Issue.record("Expected challenger acquire to fail")
        } catch {
            // Expected alreadyRunning.
        }

        var killCalls: [(pid_t, Int32)] = []
        #expect(throws: OrphanSweepError.lockNotHeld) {
            _ = try OrphanSweeper.sweepOrphans(
                lock: challenger,
                recorded: [ChildProcessIdentity(pid: 5151, startTime: 1_700_000_200)],
                liveProcesses: [
                    ObservedProcess(pid: 5151, startTime: 1_700_000_200, executablePath: "/bin/go2rtc"),
                ],
                selfPID: 9999,
                kill: { pid, sig in killCalls.append((pid, sig)) }
            )
        }
        #expect(killCalls.isEmpty)
    }

    @Test("targets matching (pid, startTime) regardless of translocated executable path")
    func matchesByPidAndStartTimeIgnoringPath() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = DataDirLock(dataDirectory: dir)
        try lock.acquire()
        defer { lock.release() }

        let go2rtc = ChildProcessIdentity(pid: 2001, startTime: 1_700_000_001.5)
        let python = ChildProcessIdentity(pid: 2002, startTime: 1_700_000_002.25)
        let live = [
            ObservedProcess(
                pid: 2001,
                startTime: 1_700_000_001.5,
                executablePath: "/private/var/folders/xx/AppTranslocation/ABCD/d/SentinelEye.app/Contents/Resources/bin/go2rtc"
            ),
            ObservedProcess(
                pid: 2002,
                startTime: 1_700_000_002.25,
                executablePath: "/Users/someone/Moved/SentinelEye.app/Contents/Resources/python/bin/python3.14"
            ),
            // Unrelated go2rtc with a different PID must never be killed.
            ObservedProcess(
                pid: 3001,
                startTime: 1_700_000_001.5,
                executablePath: "/Applications/SentinelEye.app/Contents/Resources/bin/go2rtc"
            ),
        ]

        var killCalls: [(pid_t, Int32)] = []
        let result = try OrphanSweeper.sweepOrphans(
            lock: lock,
            recorded: [go2rtc, python],
            liveProcesses: live,
            selfPID: 9999,
            kill: { pid, sig in killCalls.append((pid, sig)) }
        )

        #expect(result.killed == [go2rtc, python])
        #expect(result.skipped.isEmpty)
        #expect(result.remainingRecords.isEmpty)
        #expect(killCalls.map(\.0) == [2001, 2002])
        #expect(killCalls.allSatisfy { $0.1 == SIGTERM })
    }

    @Test("skips mismatched startTime (PID reuse), invalid PIDs, and self PID")
    func skipsPidReuseInvalidAndSelf() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let lock = DataDirLock(dataDirectory: dir)
        try lock.acquire()
        defer { lock.release() }

        let reused = ChildProcessIdentity(pid: 4001, startTime: 1_700_000_010)
        let negative = ChildProcessIdentity(pid: -1, startTime: 1_700_000_010)
        let zero = ChildProcessIdentity(pid: 0, startTime: 1_700_000_010)
        let selfRecord = ChildProcessIdentity(pid: 7777, startTime: 1_700_000_010)
        let alreadyGone = ChildProcessIdentity(pid: 4002, startTime: 1_700_000_010)

        let live = [
            ObservedProcess(
                pid: 4001,
                startTime: 1_700_009_999, // Different start time -> PID reused!
                executablePath: "/Applications/SentinelEye.app/Contents/Resources/bin/go2rtc"
            ),
            ObservedProcess(
                pid: 7777,
                startTime: 1_700_000_010, // Matches selfPID -> MUST skip!
                executablePath: "/Applications/SentinelEye.app/Contents/MacOS/SentinelEye"
            ),
        ]

        var killCalls: [(pid_t, Int32)] = []
        let result = try OrphanSweeper.sweepOrphans(
            lock: lock,
            recorded: [reused, negative, zero, selfRecord, alreadyGone],
            liveProcesses: live,
            selfPID: 7777,
            kill: { pid, sig in killCalls.append((pid, sig)) }
        )

        #expect(result.killed.isEmpty)
        #expect(killCalls.isEmpty)
        #expect(result.skipped.contains(reused))
        #expect(result.skipped.contains(negative))
        #expect(result.skipped.contains(zero))
        #expect(result.skipped.contains(selfRecord))
        #expect(result.remainingRecords.isEmpty)
    }
}

@Suite("Foreign-backend probe & periodic re-probe (AC-108, AC-130, SEC-c)")
struct ForeignBackendProbeTests {
    @Test("listener answering {\"go2rtc\":true} blocks launch with zero data-dir writes")
    func go2rtcTrueBlocksLaunchWithNoDataDirWrites() throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let before = try snapshotDirectoryEntries(at: dir)
        let body = Data(#"{"go2rtc":true}"#.utf8)
        let finding = ForeignProbeClassifier.classifyBackendStatus(
            port: 8007,
            response: ForeignProbeResponse(statusCode: 200, body: body)
        )

        #expect(finding == ForeignBackendFinding(port: 8007, kind: .backendStatus, recorderHost: nil))

        var machine = InstanceGuardStateMachine()
        let decision = machine.evaluateLaunch(
            findings: [finding!],
            ourRecorderHost: "192.168.1.10",
            recorderAuthFailedMarkerPresent: false
        )

        guard case let .blockLaunch(findings, startAnyway) = decision else {
            Issue.record("Expected launch to be blocked, got \(decision)")
            return
        }
        #expect(findings == [finding!])
        #expect(startAnyway == .allowedWithTypedConfirmation(requiredPhrase: "LOCK MY RECORDER"))

        let after = try snapshotDirectoryEntries(at: dir)
        #expect(before == after)
    }

    @Test("extracts recorder host when foreign /api/status includes it")
    func extractsRecorderHostFromStatus() {
        let body = Data(#"{"go2rtc":true,"recorder":{"host":"NVR.Local."}}"#.utf8)
        let finding = ForeignProbeClassifier.classifyBackendStatus(
            port: 8007,
            response: ForeignProbeResponse(statusCode: 200, body: body)
        )
        #expect(finding == ForeignBackendFinding(port: 8007, kind: .backendStatus, recorderHost: "NVR.Local."))
    }

    @Test("ignores non-Sentinel JSON responses lacking go2rtc key")
    func ignoresUnrelatedJSON() {
        let body = Data(#"{"ok":true,"service":"other"}"#.utf8)
        let finding = ForeignProbeClassifier.classifyBackendStatus(
            port: 8007,
            response: ForeignProbeResponse(statusCode: 200, body: body)
        )
        #expect(finding == nil)
    }

    @Test("go2rtc 401 Basic realm=\"go2rtc\" counts as foreign backend (AC-108)")
    func go2rtc401CountsAsForeign() {
        let finding = ForeignProbeClassifier.classifyGo2rtcStreams(
            port: 1984,
            response: ForeignProbeResponse(
                statusCode: 401,
                body: Data(),
                wwwAuthenticate: #"Basic realm="go2rtc""#
            )
        )
        #expect(finding == ForeignBackendFinding(port: 1984, kind: .go2rtcAPI, recorderHost: nil))
    }

    @Test("configurable probe ports exclude our own active ports")
    func configurablePortsExcludeOwnPorts() {
        let ports = ForeignProbeClassifier.probePortsToCheck(
            configuredPorts: [8007, 8009, 51234, 8007],
            excludedPorts: [51234, 51235]
        )
        #expect(ports == [8007, 8009])
    }

    @Test("periodic re-probe (virtual clock 30 s) raises banner when foreign appears after launch")
    func periodicReprobeRaisesAndRepeatsBanner() {
        var machine = InstanceGuardStateMachine()
        let launch = machine.evaluateLaunch(
            findings: [],
            ourRecorderHost: "192.168.1.10",
            recorderAuthFailedMarkerPresent: false
        )
        #expect(launch == .allowStart)
        #expect(!machine.bannerActive)

        let foreign = ForeignBackendFinding(port: 8007, kind: .backendStatus, recorderHost: nil)

        // At t = 30 s: foreign backend appears -> show banner + schedule next in 30 s.
        let t30 = machine.handlePeriodicProbe(findings: [foreign], now: 30)
        #expect(machine.bannerActive)
        #expect(machine.lastFindings == [foreign])
        #expect(t30.contains(.scheduleNextProbe(after: 30)))
        let hasBanner30 = t30.contains { effect in
            if case let .showBanner(f, msg) = effect {
                return f == [foreign] && msg.contains("8007")
            }
            return false
        }
        #expect(hasBanner30)

        // Dismiss banner -> still schedules next probe in 30 s.
        let dismissed = machine.dismissBanner(now: 35)
        #expect(!machine.bannerActive)
        #expect(dismissed == [.scheduleNextProbe(after: 30)])

        // At t = 60 s: foreign still present -> banner returns!
        let t60 = machine.handlePeriodicProbe(findings: [foreign], now: 60)
        #expect(machine.bannerActive)
        #expect(t60.contains(.scheduleNextProbe(after: 30)))
        let hasBanner60 = t60.contains { effect in
            if case let .showBanner(f, _) = effect {
                return f == [foreign]
            }
            return false
        }
        #expect(hasBanner60)

        // At t = 90 s: foreign gone -> clear banner.
        let t90 = machine.handlePeriodicProbe(findings: [], now: 90)
        #expect(!machine.bannerActive)
        #expect(machine.lastFindings.isEmpty)
        #expect(t90 == [.clearBanner, .scheduleNextProbe(after: 30)])
    }

    @Test("stopMyVideoEngine emits stopOwnBackend effect")
    func stopMyVideoEngineEmitsEffect() {
        var machine = InstanceGuardStateMachine()
        let effects = machine.stopMyVideoEngine(now: 42)
        #expect(effects == [.stopOwnBackend])
    }
}

@Suite("Start anyway policy (SEC-c, AC-130)")
struct StartAnywayPolicyTests {
    @Test("disabled when foreign backend polls same recorder host (case-insensitive, trailing dot ignored)")
    func disabledForSameRecorderHost() {
        let finding = ForeignBackendFinding(port: 8007, kind: .backendStatus, recorderHost: "DVR.Home.Local.")
        let policy = InstanceGuardPolicy.startAnywayPolicy(
            findings: [finding],
            ourRecorderHost: "dvr.home.local",
            recorderAuthFailedMarkerPresent: false
        )
        #expect(policy == .disabledSameRecorderHost(host: "DVR.Home.Local."))
        #expect(!InstanceGuardPolicy.canConfirmStartAnyway(policy: policy, typedText: "LOCK MY RECORDER"))
    }

    @Test("disabled when recorder_auth_failed.json marker is present in data dir or import source")
    func disabledWhenRecorderLockMarkerPresent() {
        let finding = ForeignBackendFinding(port: 8007, kind: .backendStatus, recorderHost: nil)

        let localMarker = InstanceGuardPolicy.startAnywayPolicy(
            findings: [finding],
            ourRecorderHost: "192.168.1.10",
            recorderAuthFailedMarkerPresent: true
        )
        #expect(localMarker == .disabledRecorderLocked)
        #expect(!InstanceGuardPolicy.canConfirmStartAnyway(policy: localMarker, typedText: "LOCK MY RECORDER"))

        let importMarker = InstanceGuardPolicy.startAnywayPolicy(
            findings: [finding],
            ourRecorderHost: "192.168.1.10",
            recorderAuthFailedMarkerPresent: false,
            importSourceAuthFailedMarkerPresent: true
        )
        #expect(importMarker == .disabledRecorderLocked)
        #expect(!InstanceGuardPolicy.canConfirmStartAnyway(policy: importMarker, typedText: "LOCK MY RECORDER"))
    }

    @Test("requires exact typed confirmation when foreign host is unknown and no marker is present")
    func requiresExactTypedConfirmation() {
        let finding = ForeignBackendFinding(port: 8007, kind: .backendStatus, recorderHost: "192.168.1.99")
        let policy = InstanceGuardPolicy.startAnywayPolicy(
            findings: [finding],
            ourRecorderHost: "192.168.1.10",
            recorderAuthFailedMarkerPresent: false
        )
        #expect(policy == .allowedWithTypedConfirmation(requiredPhrase: "LOCK MY RECORDER"))
        #expect(!InstanceGuardPolicy.canConfirmStartAnyway(policy: policy, typedText: ""))
        #expect(!InstanceGuardPolicy.canConfirmStartAnyway(policy: policy, typedText: "lock my recorder"))
        #expect(!InstanceGuardPolicy.canConfirmStartAnyway(policy: policy, typedText: "LOCK MY RECORDER "))
        #expect(InstanceGuardPolicy.canConfirmStartAnyway(policy: policy, typedText: "LOCK MY RECORDER"))

        // Audit log line must not leak the recorder host.
        let logLine = InstanceGuardPolicy.startAnywayLogMessage(findings: [finding])
        #expect(!logLine.contains("192.168.1.99"))
        #expect(logLine.contains("8007"))
    }
}

@Suite("PortInUseParser (AC-109)")
struct PortInUseParserTests {
    @Test("parses lsof -Fpc output and formats user-facing message")
    func parsesLsofOutputAndFormatsMessage() {
        let output = """
        p12345
        cpython3.14
        p67890
        cgo2rtc
        """
        let holders = PortInUseParser.parseLsofFpc(output)
        #expect(holders == [
            PortHolder(pid: 12345, command: "python3.14"),
            PortHolder(pid: 67890, command: "go2rtc"),
        ])
        #expect(
            PortInUseParser.message(port: 18007, holders: [holders[0]])
                == "Port 18007 is in use by python3.14 (pid 12345)"
        )
    }

    @Test("handles empty lsof output gracefully")
    func handlesEmptyOutput() {
        #expect(PortInUseParser.parseLsofFpc("").isEmpty)
        #expect(PortInUseParser.message(port: 18007, holders: []) == "Port 18007 is in use by another process")
    }
}
