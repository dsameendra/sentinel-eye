// U-INT review: the sweep and the process records against real processes.

import SentinelCore
@testable import SentinelEye
import XCTest

@MainActor
final class OrphanSweepAppTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")
    private var started: [Process] = []
    private var output = Pipe()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sentinel-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for process in started where process.isRunning { kill(process.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeGuard() -> InstanceGuard {
        InstanceGuard(dataDirectory: directory, configuredBackendPorts: [], configuredGo2rtcPort: nil)
    }

    /// Returns once the script has written its first byte.
    private func spawn(_ script: String, input: Pipe? = nil) throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        output = Pipe()
        process.standardOutput = output
        if let input { process.standardInput = input }
        try process.run()
        _ = output.fileHandleForReading.readData(ofLength: 1)
        started.append(process)
        return process.processIdentifier
    }

    private func recordedPIDs(_ instance: InstanceGuard) -> [pid_t] {
        guard let data = try? Data(contentsOf: instance.childrenStateURL) else { return [] }
        return ((try? JSONDecoder().decode([ChildProcessIdentity].self, from: data)) ?? []).map(\.pid)
    }

    func testAnOrphanThatIgnoresTermIsKilled() async throws {
        let pid = try spawn("trap '' TERM; echo; while :; do sleep 0.1; done")
        let previous = makeGuard()
        _ = previous.acquireLockAndSweepOrphans()
        previous.recordChildProcess(pid: pid)
        previous.releaseLock()

        let next = makeGuard()
        guard case let .success(result) = next.acquireLockAndSweepOrphans() else { return XCTFail("no lock") }
        XCTAssertEqual(result.killed.map(\.pid), [pid])
        XCTAssertEqual(recordedPIDs(next), [pid], "it stays on record until it is gone")
        let survivors = await next.finishSweep(result, termGraceSeconds: 0.5)
        XCTAssertTrue(survivors.isEmpty)
        XCTAssertEqual(recordedPIDs(next), [])
        for process in started { process.waitUntilExit() }
        XCTAssertEqual(started[0].terminationReason, .uncaughtSignal)
        XCTAssertEqual(started[0].terminationStatus, SIGKILL)
    }

    func testTheRecordFollowsTheProcessGroup() throws {
        let instance = makeGuard()
        _ = instance.acquireLockAndSweepOrphans()
        let go = Pipe()
        let leader = try spawn("echo; read x; sleep 30 & echo; wait", input: go)
        XCTAssertEqual(getpgid(leader), leader)
        instance.refreshProcessGroup(leader, now: 100)
        XCTAssertEqual(recordedPIDs(instance), [leader])

        // Started later, like go2rtc after a crash: in the group, but not there at connect time.
        try go.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        _ = output.fileHandleForReading.readData(ofLength: 1)
        instance.refreshProcessGroup(leader, now: 101)
        XCTAssertEqual(recordedPIDs(instance), [leader], "health probes come every second; the record needn't")
        instance.refreshProcessGroup(leader, now: 120)
        let recorded = recordedPIDs(instance)
        XCTAssertEqual(recorded.count, 2)
        for pid in recorded where pid != leader { kill(pid, SIGKILL) }
    }
}
