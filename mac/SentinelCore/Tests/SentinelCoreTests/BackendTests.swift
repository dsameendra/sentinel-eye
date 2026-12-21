// U-23 / AC-101, AC-102, AC-113, AC-019: BackendEnvironment, PortPicker, DataDirectory.
//
// Expected public Swift API in SentinelCore (pure Foundation/Darwin, no AppKit/SwiftUI):
//
//   public struct BackendEnvironmentConfig: Sendable, Equatable {
//       public let dataDirectory: String
//       public let webrtcPort: UInt16
//       public let webrtcBind: String
//       public let ffmpegPath: String
//       public let ffprobePath: String
//       public let go2rtcPath: String
//       public let version: String
//       public let appSecret: String
//       public let bundleResourcesBinPath: String
//       public let homeDirectory: String
//       public let temporaryDirectory: String
//       public init(
//           dataDirectory: String,
//           webrtcPort: UInt16,
//           webrtcBind: String,
//           ffmpegPath: String,
//           ffprobePath: String,
//           go2rtcPath: String,
//           version: String,
//           appSecret: String,
//           bundleResourcesBinPath: String,
//           homeDirectory: String,
//           temporaryDirectory: String
//       )
//   }
//
//   public enum BackendEnvironment {
//       public static let allowedKeys: Set<String>
//       public static func make(_ config: BackendEnvironmentConfig) -> [String: String]
//   }
//
//   public struct PortAllocation: Equatable, Sendable {
//       public let serverPort: UInt16
//       public let webrtcPort: UInt16
//       public init(serverPort: UInt16, webrtcPort: UInt16)
//   }
//
//   public enum PortPickerError: Error, Equatable, Sendable {
//       case busy(port: UInt16)
//       case exhausted
//   }
//
//   public enum PortPicker {
//       public static let lanServerPort: UInt16 // 18007
//       public static let lanWebRTCPort: UInt16 // 18555
//       public static let forbiddenPorts: Set<UInt16>
//       public static func pick(lanEnabled: Bool) throws(PortPickerError) -> PortAllocation
//   }
//
//   public enum DataDirectoryError: Error, Equatable, Sendable {
//       case symlink(path: String)
//       case forbiddenLocation(path: String)
//       case wrongOwner(path: String, ownerUID: uid_t, expectedUID: uid_t)
//       case ioError(path: String, message: String)
//   }
//
//   public enum DataDirectory {
//       @discardableResult
//       public static func prepare(
//           at url: URL,
//           homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
//           expectedUID: uid_t = getuid()
//       ) throws(DataDirectoryError) -> URL
//   }

import Darwin
import Foundation
import Testing

@testable import SentinelCore

private func makeScratchDirectory(prefix: String = "sentinel-u23-tests") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func bindLoopbackListener(port: UInt16) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw POSIXError(.EIO)
    }

    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else {
        let code = POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE
        close(fd)
        throw POSIXError(code)
    }

    guard listen(fd, 4) == 0 else {
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        close(fd)
        throw POSIXError(code)
    }

    return fd
}

@Suite("BackendEnvironment (AC-101, AC-019)")
struct BackendEnvironmentTests {
    static let expectedAllowList: Set<String> = [
        "SENTINEL_DATA",
        "SENTINEL_WEBRTC_PORT",
        "SENTINEL_WEBRTC_BIND",
        "SENTINEL_FFMPEG",
        "SENTINEL_FFPROBE",
        "SENTINEL_GO2RTC",
        "SENTINEL_VERSION",
        "SENTINEL_APP_SECRET",
        "PATH",
        "SENTINEL_APP_MODE",
        "HOME",
        "TMPDIR",
        "LANG",
    ]

    static func sampleConfig(
        dataDirectory: String = "/Users/tester/Library/Application Support/SentinelEye"
    ) -> BackendEnvironmentConfig {
        BackendEnvironmentConfig(
            dataDirectory: dataDirectory,
            webrtcPort: 49152,
            webrtcBind: "127.0.0.1",
            ffmpegPath: "/tmp/se-bin/ffmpeg",
            ffprobePath: "/tmp/se-bin/ffprobe",
            go2rtcPath: "/Applications/SentinelEye.app/Contents/Resources/bin/go2rtc",
            version: "1.2.3",
            appSecret: String(repeating: "a", count: 43),
            bundleResourcesBinPath: "/Applications/SentinelEye.app/Contents/Resources/bin",
            homeDirectory: "/Users/tester",
            temporaryDirectory: "/var/folders/test/T/"
        )
    }

    @Test("contains exact SPEC section 1.6 allow-list keys and values")
    func exactAllowListAndValues() {
        #expect(BackendEnvironment.allowedKeys == Self.expectedAllowList)

        let config = Self.sampleConfig()
        let env = BackendEnvironment.make(config)

        #expect(Set(env.keys) == Self.expectedAllowList)
        #expect(env.count == 13)
        #expect(env["SENTINEL_DATA"] == config.dataDirectory)
        #expect(env["SENTINEL_WEBRTC_PORT"] == "49152")
        #expect(env["SENTINEL_WEBRTC_BIND"] == "127.0.0.1")
        #expect(env["SENTINEL_FFMPEG"] == config.ffmpegPath)
        #expect(env["SENTINEL_FFPROBE"] == config.ffprobePath)
        #expect(env["SENTINEL_GO2RTC"] == config.go2rtcPath)
        #expect(env["SENTINEL_VERSION"] == "1.2.3")
        #expect(env["SENTINEL_APP_SECRET"] == config.appSecret)
        #expect(env["PATH"] == config.bundleResourcesBinPath)
        #expect(env["SENTINEL_APP_MODE"] == "1")
        #expect(env["HOME"] == config.homeDirectory)
        #expect(env["TMPDIR"] == config.temporaryDirectory)
        #expect(env["LANG"] == "en_US.UTF-8")
    }

    @Test("polluted parent environment never leaks into BackendEnvironment.make")
    func pollutedParentEnvDoesNotLeak() throws {
        // Do not call setenv/unsetenv in the shared Swift Testing process:
        // mutating process environment variables (including PATH, PYTHONHOME,
        // PYTHONPATH, DYLD_INSERT_LIBRARIES, and SENTINEL_ADMIN_PASSWORD) races
        // with parallel suites that spawn Python subprocesses.
        let forbiddenKeys = [
            "SENTINEL_ADMIN_PASSWORD",
            "SENTINEL_HWACCEL",
            "SENTINEL_HWACCEL_RESOLVED",
            "PYTHONHOME",
            "PYTHONPATH",
            "DYLD_INSERT_LIBRARIES",
            "DVR_PASS",
            "HIKRELAY_FFLOG",
            "TZ",
            "SENTINEL_DATA_DIR",
            "SENTINEL_PORT",
            "SENTINEL_API_PORT",
            "SENTINEL_RTSP_PORT",
        ]

        let config = Self.sampleConfig()
        let env = BackendEnvironment.make(config)

        #expect(Set(env.keys) == Self.expectedAllowList)
        for key in forbiddenKeys {
            #expect(env[key] == nil, "Expected \(key) not to leak")
        }
        #expect(env["PATH"] == config.bundleResourcesBinPath)
        #expect(env["PATH"] != ProcessInfo.processInfo.environment["PATH"])
        #expect(!(env["PATH"] ?? "").contains(":"))

        // Prove mathematically that BackendEnvironment.swift never reads the
        // parent process environment. Use whole-word matching so prose words
        // like "environment" in doc comments do not false-positive.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SentinelCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SentinelCore
            .deletingLastPathComponent() // mac
            .deletingLastPathComponent() // repo root
        let sourceURL = repoRoot.appendingPathComponent(
            "mac/SentinelCore/Sources/SentinelCore/Backend/BackendEnvironment.swift"
        )
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let range = NSRange(source.startIndex..., in: source)
        let pattern = try NSRegularExpression(pattern: #"\b(ProcessInfo|getenv|environ)\b"#)
        let matches = pattern.matches(in: source, range: range).compactMap { match in
            Range(match.range, in: source).map { String(source[$0]) }
        }
        #expect(
            matches.isEmpty,
            "BackendEnvironment.swift must not reference parent env APIs, found: \(matches)"
        )
    }

    @Test("preserves spaces in SENTINEL_DATA verbatim (AC-019)")
    func preservesSpacesInDataPath() {
        let spacePath = "/tmp/Sentinel Test/Application Support/SentinelEye"
        let env = BackendEnvironment.make(Self.sampleConfig(dataDirectory: spacePath))
        #expect(env["SENTINEL_DATA"] == spacePath)
    }
}

@Suite("PortPicker (AC-102)", .serialized)
struct PortPickerTests {
    static let expectedForbidden: Set<UInt16> = [
        8007, 1984, 8554, 8555,
        8081, 1990, 1994, 8654, 8656, 8664, 8665,
        18007, 18555,
    ]

    @Test("forbidden set matches SPEC section 1.5 and AC-102")
    func forbiddenSetMatchesSpec() {
        #expect(PortPicker.forbiddenPorts == Self.expectedForbidden)
        #expect(PortPicker.lanServerPort == 18007)
        #expect(PortPicker.lanWebRTCPort == 18555)
    }

    @Test("LAN off picks distinct free non-forbidden ports on consecutive calls")
    func lanOffPicksDistinctFreePorts() throws {
        let first = try PortPicker.pick(lanEnabled: false)
        let second = try PortPicker.pick(lanEnabled: false)

        #expect(first.serverPort != 0)
        #expect(first.webrtcPort != 0)
        #expect(second.serverPort != 0)
        #expect(second.webrtcPort != 0)

        #expect(first.serverPort != first.webrtcPort)
        #expect(second.serverPort != second.webrtcPort)
        #expect(first.serverPort != second.serverPort)
        #expect(first.webrtcPort != second.webrtcPort)

        for port in [first.serverPort, first.webrtcPort, second.serverPort, second.webrtcPort] {
            #expect(!Self.expectedForbidden.contains(port), "Port \(port) is forbidden")
        }
    }

    @Test("LAN off still succeeds when loopback 18007 is occupied")
    func lanOffSucceedsWhen18007Occupied() throws {
        let listener = try bindLoopbackListener(port: 18007)
        defer { close(listener) }

        let allocation = try PortPicker.pick(lanEnabled: false)
        #expect(allocation.serverPort != 18007)
        #expect(allocation.webrtcPort != 18007)
        #expect(!Self.expectedForbidden.contains(allocation.serverPort))
        #expect(!Self.expectedForbidden.contains(allocation.webrtcPort))
    }

    @Test("LAN on returns fixed 18007 and 18555 when free")
    func lanOnReturnsFixedPorts() throws {
        let allocation = try PortPicker.pick(lanEnabled: true)
        #expect(allocation == PortAllocation(serverPort: 18007, webrtcPort: 18555))
    }

    @Test("LAN on refuses with busy(port: 18007) when 18007 is occupied")
    func lanOnRefusesWhen18007Occupied() throws {
        let listener = try bindLoopbackListener(port: 18007)
        defer { close(listener) }

        #expect(throws: PortPickerError.busy(port: 18007)) {
            _ = try PortPicker.pick(lanEnabled: true)
        }
    }
}

@Suite("DataDirectory (AC-113)")
struct DataDirectoryTests {
    @Test("creates absent directory with mode 0o700")
    func createsAbsentDirectory0700() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("Application Support/SentinelEye", isDirectory: true)
        let result = try DataDirectory.prepare(at: dataDir, homeDirectory: root)
        #expect(result == dataDir)

        var st = stat()
        #expect(lstat(dataDir.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o700)
        #expect((st.st_mode & S_IFMT) == S_IFDIR)
    }

    @Test("tightens existing user-owned 0o755 directory to 0o700")
    func tightensExisting0755To0700() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("SentinelEye", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        #expect(chmod(dataDir.path, 0o755) == 0)

        try DataDirectory.prepare(at: dataDir, homeDirectory: root)

        var st = stat()
        #expect(lstat(dataDir.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o700)
    }

    @Test("refuses symlink data directory")
    func refusesSymlink() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let realDir = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)

        let link = root.appendingPathComponent("SentinelEye", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realDir)

        #expect(throws: DataDirectoryError.symlink(path: link.path)) {
            _ = try DataDirectory.prepare(at: link, homeDirectory: root)
        }
    }

    @Test(
        "refuses paths under Documents, Desktop, Downloads, and iCloud Drive",
        arguments: [
            "Documents/SentinelEye",
            "Desktop/SentinelEye",
            "Downloads/SentinelEye",
            "Library/Mobile Documents/com~apple~CloudDocs/SentinelEye",
        ]
    )
    func refusesForbiddenUserLocations(relativePath: String) throws {
        let fakeHome = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        let forbidden = fakeHome.appendingPathComponent(relativePath, isDirectory: true)
        #expect(throws: DataDirectoryError.forbiddenLocation(path: forbidden.path)) {
            _ = try DataDirectory.prepare(at: forbidden, homeDirectory: fakeHome)
        }
    }

    @Test("refuses foreign-owned directory via injectable uid check")
    func refusesForeignOwnedDirectory() throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("SentinelEye", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        let actualUID = getuid()
        let otherUID = actualUID &+ 1

        #expect(throws: DataDirectoryError.wrongOwner(path: dataDir.path, ownerUID: actualUID, expectedUID: otherUID)) {
            _ = try DataDirectory.prepare(at: dataDir, homeDirectory: root, expectedUID: otherUID)
        }
    }
}
