// U-23 / AC-101, AC-102, AC-113, AC-019:
// Verifies BackendEnvironment, PortPicker, and DataDirectory are publicly accessible
// from the SentinelEye app target via `import SentinelCore`.

import Foundation
import SentinelCore
import XCTest

final class BackendEnvironmentTests: XCTestCase {
    func testBackendTypesAccessibleAndPreserveSpacePath() throws {
        let dataPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("sentinel-eye-u23-\(UUID().uuidString)")
            .appendingPathComponent("Application Support")
            .appendingPathComponent("SentinelEye", isDirectory: true)

        let allocation = try PortPicker.pick(lanEnabled: false)
        XCTAssertFalse(PortPicker.forbiddenPorts.contains(allocation.serverPort))
        XCTAssertFalse(PortPicker.forbiddenPorts.contains(allocation.webrtcPort))

        let config = BackendEnvironmentConfig(
            dataDirectory: dataPath.path,
            webrtcPort: allocation.webrtcPort,
            webrtcBind: "127.0.0.1",
            ffmpegPath: "/tmp/se-bin/ffmpeg",
            ffprobePath: "/tmp/se-bin/ffprobe",
            go2rtcPath: "/Applications/SentinelEye.app/Contents/Resources/bin/go2rtc",
            version: "1.0.0",
            appSecret: String(repeating: "x", count: 43),
            bundleResourcesBinPath: "/Applications/SentinelEye.app/Contents/Resources/bin",
            homeDirectory: "/Users/tester",
            temporaryDirectory: "/var/folders/test/T/"
        )

        let env = BackendEnvironment.make(config)
        XCTAssertEqual(Set(env.keys), BackendEnvironment.allowedKeys)
        XCTAssertEqual(env["SENTINEL_DATA"], dataPath.path)
        XCTAssertTrue(env["SENTINEL_DATA"]?.contains("Application Support/SentinelEye") == true)
        XCTAssertEqual(env["SENTINEL_APP_MODE"], "1")
        XCTAssertEqual(env["LANG"], "en_US.UTF-8")

        let prepared = try DataDirectory.prepare(at: dataPath)
        defer { try? FileManager.default.removeItem(at: dataPath.deletingLastPathComponent().deletingLastPathComponent()) }
        XCTAssertEqual(prepared, dataPath)
    }
}
