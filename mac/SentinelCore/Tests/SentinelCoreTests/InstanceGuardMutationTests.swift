// U-25 mutation-kill companion tests:
// - M01: DataDirLock.acquire must use O_NOFOLLOW and refuse a symlink at .app.lock with .ioError.
// - M09: ForeignProbeClassifier.classifyGo2rtcStreams must require realm="go2rtc" on HTTP 401.
// - M18: PortInUseParser.parseLsofFpc must deduplicate (pid, command) records while preserving order.

import Darwin
import Foundation
import Testing

@testable import SentinelCore

private func makeMutationScratchDir(prefix: String = "sentinel-u25-mut") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: NSNumber(value: 0o700)]
    )
    return dir
}

@Suite("InstanceGuard mutation survivors (M01, M09, M18)")
struct InstanceGuardMutationTests {
    @Test("M01: DataDirLock.acquire refuses symlink at .app.lock with .ioError without following it")
    func acquireRefusesSymlinkWithIOError() throws {
        let dataDir = try makeMutationScratchDir(prefix: "sentinel-u25-m01-data")
        let outsideDir = try makeMutationScratchDir(prefix: "sentinel-u25-m01-outside")
        defer {
            try? FileManager.default.removeItem(at: dataDir)
            try? FileManager.default.removeItem(at: outsideDir)
        }

        let targetURL = outsideDir.appendingPathComponent("real-target.lock")
        let sentinelBytes = Data("untouched".utf8)
        try sentinelBytes.write(to: targetURL)
        chmod(targetURL.path, 0o600)

        let lockURL = dataDir.appendingPathComponent(InstanceGuardConstants.lockFileName)
        let rc = symlink(targetURL.path, lockURL.path)
        #expect(rc == 0)

        let lock = DataDirLock(dataDirectory: dataDir)
        do {
            try lock.acquire()
            lock.release()
            Issue.record("Expected acquire() to throw .ioError for symlinked .app.lock")
        } catch {
            guard case let .ioError(path, _) = error else {
                Issue.record("Expected .ioError for symlinked .app.lock, got \(error)")
                return
            }
            #expect(path == lockURL.path)
        }

        #expect(!lock.isHeld)

        // Ensure the symlink itself was not replaced and the external target was not altered.
        var st = stat()
        #expect(lstat(lockURL.path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFLNK)
        #expect((try Data(contentsOf: targetURL)) == sentinelBytes)
    }

    @Test("M09: classifyGo2rtcStreams rejects 401 with non-go2rtc realm and accepts realm=\"go2rtc\"")
    func classifyGo2rtcStreamsRequiresGo2rtcRealm() {
        let rejected = ForeignProbeClassifier.classifyGo2rtcStreams(
            port: 1984,
            response: ForeignProbeResponse(
                statusCode: 401,
                body: Data(),
                wwwAuthenticate: #"Basic realm="other""#
            )
        )
        #expect(rejected == nil)

        let accepted = ForeignProbeClassifier.classifyGo2rtcStreams(
            port: 1984,
            response: ForeignProbeResponse(
                statusCode: 401,
                body: Data(),
                wwwAuthenticate: #"Basic realm="go2rtc""#
            )
        )
        #expect(accepted == ForeignBackendFinding(port: 1984, kind: .go2rtcAPI, recorderHost: nil))
    }

    @Test("M18: PortInUseParser.parseLsofFpc deduplicates (pid, command) records preserving order")
    func parseLsofFpcDeduplicatesPreservingOrder() {
        let output = """
        p12345
        cpython3.14
        p67890
        cgo2rtc
        p12345
        cpython3.14
        p11111
        cffmpeg
        p67890
        cgo2rtc
        """
        let holders = PortInUseParser.parseLsofFpc(output)
        #expect(holders == [
            PortHolder(pid: 12345, command: "python3.14"),
            PortHolder(pid: 67890, command: "go2rtc"),
            PortHolder(pid: 11111, command: "ffmpeg"),
        ])
    }
}
