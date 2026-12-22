import Darwin
import Foundation
import SentinelCore
import XCTest

@testable import SentinelEye

/// Minimal single-shot/multi-request loopback TCP listener returning a canned HTTP response.
private final class ScriptedHTTPListener: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let responseBytes: [UInt8]
    private let acceptThread: Thread
    private let stopLock = NSLock()
    private var stopped = false

    init(statusLine: String = "HTTP/1.1 200 OK", body: String) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }

        guard listen(fd, 8) == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &length)
            }
        }
        guard named == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: assigned.sin_port)

        let bodyData = Data(body.utf8)
        let response = "\(statusLine)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n\(body)"
        self.responseBytes = Array(response.utf8)

        let state = ListenerState(listenFD: fd, responseBytes: self.responseBytes)
        self.acceptThread = Thread {
            state.serve()
        }
        self.acceptThread.name = "ScriptedHTTPListener-\(self.port)"
        self.acceptThread.start()
    }

    deinit {
        stop()
    }

    func stop() {
        stopLock.lock()
        guard !stopped else {
            stopLock.unlock()
            return
        }
        stopped = true
        stopLock.unlock()

        _ = shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }

    private final class ListenerState: @unchecked Sendable {
        let listenFD: Int32
        let responseBytes: [UInt8]

        init(listenFD: Int32, responseBytes: [UInt8]) {
            self.listenFD = listenFD
            self.responseBytes = responseBytes
        }

        func serve() {
            var requestBuf = [UInt8](repeating: 0, count: 4096)
            while true {
                let clientFD = accept(listenFD, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                _ = read(clientFD, &requestBuf, requestBuf.count)
                responseBytes.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        let n = write(clientFD, base.advanced(by: written), raw.count - written)
                        if n <= 0 { break }
                        written += n
                    }
                }
                close(clientFD)
            }
        }
    }
}

final class InstanceGuardAppTests: XCTestCase {
    private func makeScratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sentinel-u25-app-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        return dir
    }

    @MainActor
    func testForeignBackendListenerBlocksLaunchWithZeroDataDirWrites() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let listener = try ScriptedHTTPListener(body: #"{"go2rtc":true}"#)
        defer { listener.stop() }

        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(before.isEmpty)

        let guardCoord = InstanceGuard(
            dataDirectory: dir,
            configuredBackendPorts: [listener.port],
            configuredGo2rtcPort: nil,
            ourRecorderHostProvider: { "192.168.1.10" },
            excludedPortsProvider: { [] }
        )

        let decision = await guardCoord.checkBeforeLaunch()
        guard case let .blockLaunch(findings, startAnyway) = decision else {
            return XCTFail("Expected blockLaunch for foreign backend returning {\"go2rtc\":true}, got \(decision)")
        }

        XCTAssertEqual(
            findings,
            [ForeignBackendFinding(port: listener.port, kind: .backendStatus, recorderHost: nil)]
        )
        XCTAssertEqual(
            startAnyway,
            .allowedWithTypedConfirmation(requiredPhrase: InstanceGuardConstants.startAnywayConfirmationPhrase)
        )
        XCTAssertTrue(guardCoord.isLaunchBlocked)
        XCTAssertFalse(guardCoord.lock.isHeld)

        // Zero writes to data directory when blocked.
        let after = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(before, after)
    }

    func testInspectPortInUseIdentifiesLiveListener() throws {
        let listener = try ScriptedHTTPListener(body: #"{"ok":true}"#)
        defer { listener.stop() }

        let info = InstanceGuard.inspectPortInUse(port: listener.port, timeoutSeconds: 3.0)
        XCTAssertFalse(info.holders.isEmpty, "Expected lsof to find our live test listener on port \(listener.port)")
        XCTAssertTrue(info.holders.contains { $0.pid == getpid() })
        XCTAssertTrue(info.message.contains("Port \(listener.port) is in use by"))
    }
}
