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

    @Test func dropsStreamAddressesVerificationCodesAndTheRecordersHost() {
        let text = """
        ok start
        opening rtsp://10.1.1.1:554/Streaming/Channels/101
        opening RTSPS://cam/1
        stream Verification code: ABCDEF
        timed out talking to DVR.home.lan
        ok end
        """
        #expect(LaunchLogTail.make(from: text, secrets: [], recorderHost: "dvr.home.lan") == "ok start\nok end")
        #expect(LaunchLogTail.make(from: "ok start", secrets: [], recorderHost: "") == "ok start")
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

@Suite("Why a listener isn't ours")
struct ListenerClassificationTests {
    private let backend = ProcessIdentity(pid: 200, startTime: Date(timeIntervalSince1970: 5))
    private let foreign = ProcessIdentity(pid: 300, startTime: Date(timeIntervalSince1970: 6))

    private func classify(_ records: [ListenerOwnerRecord], guardian: pid_t = 100) -> ListenerFinding {
        let parents: [Int32: Int32] = [200: 100, 300: 1]
        return BackendListener.classify(records: records, guardianPID: guardian, parentOf: { parents[$0] })
    }

    @Test func tellsAnAttackFromAnUnknown() {
        #expect(classify([.owned(backend)]) == .ours(backend))
        #expect(classify([]) == .unknown(.noListener))
        #expect(classify([.unreadable]) == .unknown(.unreadable))
        #expect(classify([.owned(backend), .unreadable]) == .unknown(.unreadable))
        #expect(classify([.owned(foreign)]) == .foreign)
        #expect(classify([.unreadable, .owned(foreign)]) == .foreign)
        let vanished = ProcessIdentity(pid: 400, startTime: Date(timeIntervalSince1970: 7))
        #expect(classify([.owned(vanished)]) == .unknown(.unreadable))
        #expect(classify([.owned(backend)], guardian: 0) == .unknown(.unreadable))
    }
}

/// Answers each look at the process table with the next scripted result, repeating the last one.
private final class ScriptedTable: ProcessTableProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [[ListenerOwnerRecord]]
    private(set) var looks = 0

    init(_ answers: [[ListenerOwnerRecord]]) { self.answers = answers }

    func tcpListeners(onPort port: UInt16) throws -> [ListenerOwnerRecord] {
        lock.withLock {
            looks += 1
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
    }
}

@Suite("Connection to an owner that can't be confirmed")
struct UnknownOwnerConnectionTests {
    private let backend = ProcessIdentity(pid: 200, startTime: Date(timeIntervalSince1970: 5))
    private let foreign = ProcessIdentity(pid: 300, startTime: Date(timeIntervalSince1970: 6))

    /// What verifying throws when `answers` is what the process table says, and how many transports were opened.
    private func verify(_ table: ScriptedTable) async -> (VerifiedConnectionError?, opened: Int) {
        let opened = Counter()
        let connection = VerifiedConnection(
            port: 5, secret: .generate(), expectedOwner: backend, ownership: ListenerOwnership(provider: table),
            ownershipRecheckDelay: .milliseconds(1),
            transportFactory: { host, port, options in
                opened.increment()
                return NWLoopbackTransport(host: host, port: port, options: LoopbackTransportOptions(preferNoProxies: false, useTLS: false))
            }
        )
        do {
            _ = try await connection.verifyForRequest()
            return (nil, opened.value)
        } catch {
            return (error as? VerifiedConnectionError, opened.value)
        }
    }

    @Test func unknownIsRecheckedAndRefusedUnderItsOwnName() async {
        for (records, cause) in [([], UnknownOwner.noListener), ([ListenerOwnerRecord.unreadable], .unreadable)] {
            let table = ScriptedTable([records])
            let (error, opened) = await verify(table)
            #expect(error == .ownerUnknown(port: 5, cause: cause))
            #expect(table.looks == 3)
            #expect(opened == 0)
        }
    }

    @Test func aForeignOwnerIsRefusedAtOnce() async {
        let table = ScriptedTable([[.owned(foreign)]])
        let (error, opened) = await verify(table)
        guard case .unverified = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(table.looks == 1)
        #expect(opened == 0)
    }

    @Test func anUnknownThatTurnsOutForeignIsAnAttack() async {
        let (error, opened) = await verify(ScriptedTable([[.unreadable], [.owned(foreign)]]))
        guard case .unverified = error else { Issue.record("got \(String(describing: error))"); return }
        #expect(opened == 0)
    }

    @Test func aPassingRecheckGoesOnToTheHello() async {
        // The transport is deliberately unusable: getting as far as opening it is the point.
        let (_, opened) = await verify(ScriptedTable([[.unreadable], [.owned(backend)]]))
        #expect(opened == 1)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

@Suite("Which connection errors speak against the backend")
struct FailedProofTests {
    @Test func silenceAndWrongAnswersDoButAnUnreadableOwnerDoesNot() {
        #expect(VerifiedConnectionError.unverified(port: 5, reason: "").failedToProveItself)
        #expect(VerifiedConnectionError.unanswered(port: 5, reason: "").failedToProveItself)
        let others: [VerifiedConnectionError] = [
            .ownerUnknown(port: 5, cause: .noListener), .ownerUnknown(port: 5, cause: .unreadable),
            .connectionClosed, .invalidRequest(""), .timeout,
        ]
        for error in others { #expect(!error.failedToProveItself) }
        // The live client may try again: nothing was sent, and the next look may find our engine.
        #expect(!VerifiedConnectionError.ownerUnknown(port: 5, cause: .unreadable).isFinal)
    }
}

@Suite("Orphan sweep: TERM, then KILL")
struct OrphanSweepFinishTests {
    private let stubborn = ChildProcessIdentity(pid: 10, startTime: 1)
    private let polite = ChildProcessIdentity(pid: 11, startTime: 2)
    private let reused = ChildProcessIdentity(pid: 12, startTime: 3)

    @Test func killsOnlyWhatIgnoredTermAndIsStillTheSameProcess() async {
        var alive: [pid_t: TimeInterval] = [10: 1, 11: 2, 12: 3]
        var killed: [pid_t] = []
        var pauses = 0
        let survivors = await OrphanSweeper.finishSweep(
            terminated: [stubborn, polite, reused], termPolls: 4, killPolls: 4,
            startTimeOf: { alive[$0] },
            kill: { pid, signal in
                #expect(signal == SIGKILL)
                killed.append(pid)
                alive[pid] = nil
            },
            pause: {
                pauses += 1
                if pauses == 1 { alive[11] = nil }
                if pauses == 2 { alive[12] = 99 } // Its pid now belongs to somebody else.
            }
        )
        #expect(killed == [10])
        #expect(survivors.isEmpty)
    }

    @Test func survivorsAreReturnedSoTheyStayOnRecord() async {
        let survivors = await OrphanSweeper.finishSweep(
            terminated: [stubborn], termPolls: 2, killPolls: 2, startTimeOf: { _ in 1 }, kill: { _, _ in }, pause: {}
        )
        #expect(survivors == [stubborn])
    }

    @Test func nothingToWaitForDoesNotWait() async {
        var pauses = 0
        _ = await OrphanSweeper.finishSweep(
            terminated: [], termPolls: 9, killPolls: 9, startTimeOf: { _ in nil }, kill: { _, _ in }, pause: { pauses += 1 }
        )
        #expect(pauses == 0)
    }
}

@Suite("Answers to a replaced session")
struct SessionCompareTests {
    private actor Store: KeychainStoring {
        func read(service: String, account: String) async throws -> String? { nil }
        func write(_ value: String, service: String, account: String) async throws {}
        func delete(service: String, account: String) async throws {}
    }

    @Test func aCookieIsStoredOnlyForTheSessionThatAsked() async throws {
        let core = SessionStoreCore(keychain: Store())
        #expect(await core.applySetCookie(from: ["Set-Cookie": "se_session=a"], sentCookie: nil))
        #expect(await core.cookieHeader == "se_session=a")
        #expect(await !core.applySetCookie(from: ["Set-Cookie": "se_session=late"], sentCookie: nil))
        #expect(await !core.applySetCookie(from: ["Set-Cookie": "se_session=late"], sentCookie: "se_session=old"))
        #expect(await core.cookieHeader == "se_session=a")
        #expect(await core.applySetCookie(from: ["Set-Cookie": "se_session=b"], sentCookie: "se_session=a"))
        #expect(await core.cookieHeader == "se_session=b")
    }

    @Test func onlyTheCurrentSessionCanBeEnded() async throws {
        let core = SessionStoreCore(keychain: Store())
        #expect(await core.invalidate(sentCookie: nil, currentRoute: nil, closeAllSockets: {}) == .noSession)
        _ = await core.applySetCookie(from: ["Set-Cookie": "se_session=new"], sentCookie: nil)
        #expect(await core.invalidate(sentCookie: "se_session=old", currentRoute: nil, closeAllSockets: {}) == .stale)
        #expect(await core.isSignedIn)
        #expect(await core.invalidate(sentCookie: "se_session=new", currentRoute: nil, closeAllSockets: {}) == .ended)
        #expect(await !core.isSignedIn)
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
