// U-INT: pure helpers behind the app composition root: bundle layout (SPEC 1.3), S1 log tail without secrets,
// listener identity (AC-028), recorder host for the instance guard, 2FA sign-in body, Debug backend target (AC-814).

import Foundation
@testable import SentinelCore
import Testing

@Suite("Backend bundle layout")
struct BackendBundleLayoutTests {
    private let layout = BackendBundleLayout(resourcesPath: "/A pp/Contents/Resources")

    @Test func pathsFollowTheBundleLayout() {
        #expect(layout.pythonPath == "/A pp/Contents/Resources/python/bin/python3.14")
        #expect(layout.launchPyPath == "/A pp/Contents/Resources/launch.py")
        #expect(layout.guardianPyPath == "/A pp/Contents/Resources/guardian.py")
        #expect(layout.binPath == "/A pp/Contents/Resources/bin")
        #expect(layout.go2rtcPath == "/A pp/Contents/Resources/bin/go2rtc")
        #expect(layout.ffmpegPath == "/A pp/Contents/Resources/bin/ffmpeg")
        #expect(layout.ffprobePath == "/A pp/Contents/Resources/bin/ffprobe")
    }

    @Test func everyRequiredFileIsCheckedAndNamedRelatively() {
        #expect(layout.missingItems(isExecutable: { _ in true }, isReadable: { _ in true }).isEmpty)
        let all = layout.missingItems(isExecutable: { _ in false }, isReadable: { _ in false })
        #expect(Set(all) == [
            "python/bin/python3.14", "bin/go2rtc", "bin/ffmpeg", "bin/ffprobe",
            "launch.py", "guardian.py", "serve.py", "app/server.py", "web/index.html",
        ])
        let one = layout.missingItems(isExecutable: { !$0.hasSuffix("bin/ffprobe") }, isReadable: { _ in true })
        #expect(one == ["bin/ffprobe"])
    }
}

@Suite("go2rtc path handed to the backend")
struct Go2rtcPathTests {
    private func spec(go2rtc: String) -> GuardianLaunchSpec {
        GuardianLaunchBuilder.build(GuardianLaunchConfig(
            pythonPath: "/r/python", launchPyPath: "/r/launch.py", guardianPyPath: "/r/guardian.py", appPID: 1,
            graceSeconds: 8, serverPort: 50001, lanBindAddress: nil, webrtcPort: 50002, webrtcBind: "127.0.0.1",
            dataDirectory: "/d", bundleFFmpegPath: "/r/bin/ffmpeg", bundleFFprobePath: "/r/bin/ffprobe",
            go2rtcPath: go2rtc, version: "1", appSecret: AppSecret.generate().rawValue,
            bundleResourcesBinPath: "/r/bin", homeDirectory: "/h", temporaryDirectory: "/t/"
        ))
    }

    // app/binpath.py refuses any path with whitespace, so an app in "/My Apps" needs a link to it.
    @Test func aPathWithSpacesGoesThroughALink() {
        let linked = spec(go2rtc: "/My Apps/bin/go2rtc")
        #expect(linked.environment["SENTINEL_GO2RTC"] == "/t/sentinel-eye-bin/go2rtc")
        #expect(linked.go2rtcSymlinkPath == "/t/sentinel-eye-bin/go2rtc")
    }

    @Test func aPathWithoutSpacesIsUsedAsItIs() {
        let direct = spec(go2rtc: "/r/bin/go2rtc")
        #expect(direct.environment["SENTINEL_GO2RTC"] == "/r/bin/go2rtc")
        #expect(direct.go2rtcSymlinkPath == nil)
    }
}

@Suite("Launch log tail")
struct LaunchLogTailTests {
    @Test func keepsTheLastLinesOnly() {
        let text = (1 ... 30).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let tail = LaunchLogTail.make(from: text, secrets: [])
        #expect(tail.split(separator: "\n").count == 20)
        #expect(tail.hasPrefix("line 11"))
        #expect(tail.hasSuffix("line 30"))
    }

    @Test func dropsLinesCarryingSecrets() {
        let secret = "s3cr3t-value-0123456789"
        let text = """
        ok start
        oops \(secret) here
        opening rtsp://admin:hunter2@10.0.0.9:554/ch1
        dvr Password=hunter3
        Cookie: se_session=abcdef
        X-Sentinel-App: zzz
        GET /api/app/hello?n=abc&p=http
        ok end
        """
        let tail = LaunchLogTail.make(from: text, secrets: [secret, ""])
        #expect(tail == "ok start\nok end")
    }
}

@Suite("Backend listener identity")
struct BackendListenerTests {
    private let backend = ProcessIdentity(pid: 200, startTime: Date(timeIntervalSince1970: 5))

    @Test func acceptsOnlyTheGuardiansChild() {
        let parents: [Int32: Int32] = [200: 100, 300: 1]
        #expect(BackendListener.identity(records: [.owned(backend)], guardianPID: 100, parentOf: { parents[$0] }) == backend)
        let foreign = ProcessIdentity(pid: 300, startTime: Date())
        #expect(BackendListener.identity(records: [.owned(foreign)], guardianPID: 100, parentOf: { parents[$0] }) == nil)
        #expect(BackendListener.identity(records: [.owned(backend), .owned(foreign)], guardianPID: 100, parentOf: { parents[$0] }) == nil)
        #expect(BackendListener.identity(records: [.owned(backend), .unreadable], guardianPID: 100, parentOf: { parents[$0] }) == nil)
        #expect(BackendListener.identity(records: [], guardianPID: 100, parentOf: { parents[$0] }) == nil)
        #expect(BackendListener.identity(records: [.owned(backend)], guardianPID: 0, parentOf: { _ in 0 }) == nil)
        #expect(BackendListener.identity(records: [.owned(backend)], guardianPID: 100, parentOf: { _ in nil }) == nil)
    }
}

@Suite("Recorder host for the instance guard")
struct RecorderHostTests {
    @Test func readsOnlyTheHost() {
        let json = #"{"connection":{"host":" 10.0.0.9 ","password":"x"},"channels":[]}"#
        #expect(RecorderHostReader.host(fromSettings: Data(json.utf8)) == "10.0.0.9")
        #expect(RecorderHostReader.host(fromSettings: Data(#"{"connection":{"host":""}}"#.utf8)) == nil)
        #expect(RecorderHostReader.host(fromSettings: Data("not json".utf8)) == nil)
    }
}

@Suite("Two-factor sign-in request")
struct TwoFactorLoginTests {
    // app/auth_api.py TotpLoginReq: {"challenge", "code"}; a recovery code travels in "code" too.
    @Test func bodyCarriesTheChallengeAndTheCode() throws {
        let challenge = try #require(TwoFactorChallenge.parse(Data(#"{"totp_required":true,"challenge":"abc"}"#.utf8)))
        let body = try JSONEncoder().encode(TwoFactorLoginBody(challenge: challenge, code: " 123456 "))
        let object = try JSONSerialization.jsonObject(with: body) as? [String: String]
        #expect(object == ["challenge": "abc", "code": "123456"])
        #expect(!String(describing: challenge).contains("abc"))
        #expect(!String(reflecting: TwoFactorLoginBody(challenge: challenge, code: "123456")).contains("123456"))
    }

    @Test func otherAnswersAreNotAChallenge() {
        #expect(TwoFactorChallenge.parse(Data(#"{"auth_enabled":true}"#.utf8)) == nil)
        #expect(TwoFactorChallenge.parse(Data(#"{"totp_required":false,"challenge":"abc"}"#.utf8)) == nil)
        #expect(TwoFactorChallenge.parse(Data(#"{"totp_required":true,"challenge":""}"#.utf8)) == nil)
        #expect(TwoFactorChallenge.parse(Data()) == nil)
    }
}

#if DEBUG
@Suite("Debug backend target")
struct DevBackendTargetTests {
    private let secret = String(repeating: "a", count: 43)

    @Test func needsALoopbackURLAndCarriesTheSecret() throws {
        let env = ["SENTINEL_EYE_DEV_BACKEND_URL": "http://localhost:8123", "SENTINEL_EYE_DEV_APP_SECRET": secret]
        let target = try #require(DevBackendTarget.resolve(from: env))
        #expect(target.host == "127.0.0.1")
        #expect(target.port == 8123)
        #expect(target.secret?.rawValue == secret)
        #expect(DevBackendTarget.resolve(from: ["SENTINEL_EYE_DEV_BACKEND_URL": "http://10.0.0.1:8123"]) == nil)
        #expect(DevBackendTarget.resolve(from: ["SENTINEL_EYE_DEV_BACKEND_URL": "https://127.0.0.1:8123"]) == nil)
        #expect(DevBackendTarget.resolve(from: [:]) == nil)
    }

    @Test func aMissingOrWeakSecretIsNoSecret() throws {
        let target = try #require(DevBackendTarget.resolve(from: [
            "SENTINEL_EYE_DEV_BACKEND_URL": "http://127.0.0.1:8123", "SENTINEL_EYE_DEV_APP_SECRET": "short",
        ]))
        #expect(target.secret == nil)
    }
}
#endif
