// Composition root: owns the instance guard, the supervisor, the session and the router, feeds what they report into
// the pure `LaunchFlow`, and carries out the effects it returns. The rules live in LaunchFlow; this file only wires.

import AppKit
import Foundation
import Observation
import SentinelCore

@MainActor
@Observable
final class AppModel {
    private(set) var flow = LaunchFlow()
    private(set) var twoFactor: ForcedTwoFactorController?
    private(set) var signInNotice: String?

    let context: AppContext
    private(set) var instanceGuard: InstanceGuard?

    @ObservationIgnored let source: BackendSource
    @ObservationIgnored private(set) var supervisor: Supervisor?
    @ObservationIgnored private let sockets = SocketRegistry()
    @ObservationIgnored private let secret = AppSecret.generate()
    @ObservationIgnored private var allocation: PortAllocation?
    /// Generation of the backend `session.apiClient` talks to, so its answers are attributed to that backend.
    @ObservationIgnored private var clientGeneration = 0
    @ObservationIgnored private(set) var isShuttingDown = false
    /// SwiftUI's `openWindow`, which only a view can get hold of; for the Dock menu once the window is closed.
    @ObservationIgnored var openMainWindow: (() -> Void)?

    var session: SessionStore { context.session }
    var router: Router { context.router }
    var screen: LaunchScreen { flow.screen }

    init(source: BackendSource) {
        self.source = source
        let sockets = sockets
        let session = SessionStore(
            keychain: source.keychain,
            closeAllSockets: { await sockets.closeAll() }
        )
        context = AppContext(session: session, router: Router(), sockets: sockets)
        if case let .engine(plan) = source {
            context.internalExportsDirectory = plan.dataDirectory.appendingPathComponent("exports")
        }

        session.onLaunchOutcome = { [weak self] in self?.sessionAnswered($0) }
        session.onUnverifiedBackend = { [weak self] in
            guard let self else { return }
            send(.handshakeFailed(generation: clientGeneration))
        }
        session.onUnconfirmedOwner = { [weak self] in
            guard let self else { return }
            send(.ownerUnconfirmed(generation: clientGeneration))
        }
        router.onAccountAction = { [weak self] in self?.handle($0) }
    }

    /// Called once from `applicationDidFinishLaunching`, not from a view: the app may start without a window.
    func start() {
        #if DEBUG
        if case .inert = source { return }
        #endif
        send(.begin)
    }

    // MARK: - Actions from views

    func retry() {
        send(.retry)
    }

    func startAnyway(typedText: String) {
        guard let instanceGuard else { return }
        // A refusal means the policy changed since the sheet appeared; check again so the sheet shows the new reason.
        send(instanceGuard.confirmStartAnyway(typedText: typedText) ? .startAnywayConfirmed : .retry)
    }

    func cancelSignIn() {
        send(.signInCancelled)
    }

    var canResetSignIn: Bool {
        flow.canResetSignIn
    }

    func requestReset() {
        signInNotice = nil
        send(.resetRequested)
    }

    var resetConfiguration: ResetRunnerConfiguration? {
        guard case let .engine(plan) = source else { return nil }
        return plan.resetConfiguration
    }

    func finishReset() {
        send(.resetFinished)
    }

    private func handle(_ action: AccountMenuAction) {
        switch action {
        case .signOut, .signOutDevice:
            Task { await session.signOut() }
        case .signIn:
            send(.signInRequested)
        case .turnOnSignIn, .pairScreen:
            router.navigate(to: .settings(tab: .security))
        case .openAccount, .openUsersAndSecurity:
            break // The router navigates by itself.
        }
    }

    // MARK: - Shutdown

    var needsShutdown: Bool {
        guard let supervisor else { return false }
        if supervisor.isStopping { return true }
        switch supervisor.state {
        case .idle, .stopped: return false
        default: return true
        }
    }

    func shutDown(completion: @escaping @MainActor @Sendable () -> Void) {
        isShuttingDown = true
        guard let supervisor else {
            completion()
            return
        }
        supervisor.stop {
            self.instanceGuard?.clearExitedChildProcesses()
            self.instanceGuard?.releaseLock()
            completion()
        }
    }

    func log(_ message: String) {
        guard case let .engine(plan) = source, plan.missingItems.isEmpty else { return }
        Supervisor.appendLogLine(message, to: plan.supervisorLogPath)
    }

    // MARK: - Flow

    private func send(_ event: LaunchEvent) {
        guard !isShuttingDown else { return }
        var next = flow
        let effects = next.handle(event)
        // The supervisor repeats `.healthy` every second; don't invalidate every view for it.
        if next != flow { flow = next }
        context.isRestarting = flow.isRestarting
        for effect in effects {
            perform(effect)
        }
        if screen != .forcedTwoFactor { twoFactor = nil }
        let isShellOpen = if case .shell = screen { true } else { false }
        if context.isShellOpen != isShellOpen { context.isShellOpen = isShellOpen }
    }

    private func perform(_ effect: LaunchEffect) {
        switch effect {
        case .runPreflight:
            Task { await runPreflight() }
        case .startEngine:
            startEngine()
        case .stopEngine:
            supervisor?.stop {}
        case .activateOtherInstance:
            activateOtherInstance()
        case let .connect(endpoint, generation):
            Task { await connect(to: endpoint, generation: generation) }
        case let .reportSecurityFailure(port):
            supervisor?.reportSecurityFailure(.failedHello(port: port))
        case let .openShell(me):
            openShell(me)
        case .closeShell:
            context.features.close()
            router.isDirty = false
            router.cancelDiscard()
            router.dismissToast()
        case .beginTwoFactor:
            let controller = ForcedTwoFactorController(context: context)
            twoFactor = controller
            Task { await controller.begin() }
        case .authorizeReset:
            Task { await authorizeReset() }
        case .stopEngineForReset:
            stopEngine(then: .engineStoppedForReset)
        case .stopEngineForRetry:
            stopEngine(then: .engineStoppedForRetry)
        }
    }

    private func stopEngine(then event: LaunchEvent) {
        guard let supervisor else {
            send(event)
            return
        }
        supervisor.stop {
            self.instanceGuard?.clearExitedChildProcesses()
            self.send(event)
        }
    }

    // MARK: - Preflight (AC-103: data directory, lock, probe, then spawn)

    private func runPreflight() async {
        let plan: EnginePlan
        switch source {
        case let .engine(enginePlan):
            plan = enginePlan
        case let .invalid(message):
            send(.preflightFailed(message))
            return
        #if DEBUG
        case let .external(target):
            send(.externalBackend(port: target.port))
            return
        case .inert:
            return
        #endif
        }

        // Before anything is written: a build without the backend must not create data or take the lock.
        guard plan.missingItems.isEmpty else {
            send(.preflightFailed(
                "This copy of Sentinel Eye is incomplete. Missing: \(plan.missingItems.joined(separator: ", ")). "
                    + "Install it again, then reopen it."
            ))
            return
        }

        do {
            try DataDirectory.prepare(at: plan.dataDirectory)
        } catch {
            send(.preflightFailed(Self.describe(error)))
            return
        }

        let guardian = instanceGuard ?? makeInstanceGuard(plan)
        instanceGuard = guardian
        let isFirstCheck = !guardian.lock.isHeld
        // On every check, not only the first: a process that outlived a stop is still on record.
        switch guardian.acquireLockAndSweepOrphans() {
        case let .success(sweep):
            if isFirstCheck {
                LaunchLogFile.rotateIfLarge(plan.supervisorLogPath)
                LaunchLogFile.rotateIfLarge(plan.backendLogPath)
                log("data directory ready, lock held")
            }
            let survivors = await guardian.finishSweep(sweep)
            guard survivors.isEmpty else {
                let pids = survivors.map { String($0.pid) }.joined(separator: ", ")
                log("orphaned process(es) could not be killed: pid=\(pids)")
                send(.preflightFailed("An earlier video engine is still running (process \(pids)). Restart your Mac if it doesn't stop."))
                return
            }
        case .failure(.alreadyRunning):
            send(.alreadyRunning)
            return
        case .failure(.ioError(_, let message)):
            send(.preflightFailed("The data folder can't be locked: \(message)."))
            return
        }

        switch await guardian.checkBeforeLaunch() {
        case .allowStart:
            log("probes clean")
            send(.preflightPassed)
        case let .blockLaunch(findings, policy):
            log("another backend found, nothing started")
            send(.foreignBackend(findings, policy))
        }
    }

    private func makeInstanceGuard(_ plan: EnginePlan) -> InstanceGuard {
        return InstanceGuard(
            dataDirectory: plan.dataDirectory,
            configuredBackendPorts: plan.foreignProbePorts,
            configuredGo2rtcPort: plan.foreignGo2rtcPort,
            ourRecorderHostProvider: { Self.recorderHost(in: plan) },
            excludedPortsProvider: { [weak self] in
                MainActor.assumeIsolated {
                    guard let allocation = self?.allocation else { return [] }
                    return [allocation.serverPort, allocation.webrtcPort]
                }
            },
            logFilePath: plan.supervisorLogPath,
            onStopOwnBackend: { [weak self] in self?.send(.stopEngineRequested) }
        )
    }

    private static func recorderHost(in plan: EnginePlan) -> String? {
        (try? Data(contentsOf: plan.dataDirectory.appendingPathComponent("settings.json")))
            .flatMap(RecorderHostReader.host(fromSettings:))
    }

    private static func describe(_ error: DataDirectoryError) -> String {
        switch error {
        case .symlink:
            "The data folder is a link to another place. Replace it with a real folder, then try again."
        case .forbiddenLocation:
            "The data folder is in a place that iCloud or other apps can change. Move it, then try again."
        case .wrongOwner:
            "The data folder belongs to another user of this Mac."
        case let .ioError(_, message):
            "The data folder can't be used: \(message)."
        }
    }

    // MARK: - Engine

    private func startEngine() {
        guard case let .engine(plan) = source else { return }
        let supervisor = supervisor ?? makeSupervisor(plan)
        self.supervisor = supervisor
        // `start()` only works once per process; after a stop or a failure the machine needs `retry()`.
        if case .idle = supervisor.state {
            supervisor.start()
        } else {
            supervisor.retry()
        }
        if !plan.foreignProbePorts.isEmpty || plan.foreignGo2rtcPort != nil {
            instanceGuard?.startPeriodicProbing()
        }
    }

    private func makeSupervisor(_ plan: EnginePlan) -> Supervisor {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let secret = secret
        let supervisor = Supervisor(
            logFilePath: plan.supervisorLogPath,
            backendLogPath: plan.backendLogPath,
            portAllocator: { () throws(PortPickerError) in try plan.allocatePorts() },
            configProvider: { [weak self] allocation in
                self?.allocation = allocation
                return plan.launchConfig(allocation: allocation, secret: secret, version: version)
            }
        )
        supervisor.onSpawn = { [weak self] pid in
            self?.instanceGuard?.recordChildProcess(pid: pid)
        }
        supervisor.onStateChange = { [weak self] state in
            var tail = ""
            if case .failed = state {
                tail = LaunchLogTail.make(
                    from: LaunchLogFile.tail(plan.backendLogPath),
                    secrets: [secret.rawValue],
                    recorderHost: Self.recorderHost(in: plan)
                )
            }
            if case let .healthy(_, guardian) = state, guardian > 0 {
                self?.instanceGuard?.refreshProcessGroup(guardian)
            }
            self?.send(.engine(state, logTail: tail))
        }
        supervisor.onPortFailure = { [weak self] in self?.portFailed($0) }
        return supervisor
    }

    private func portFailed(_ error: PortPickerError) {
        switch error {
        case let .busy(port):
            Task {
                let holders = await Task.detached { InstanceGuard.inspectPortInUse(port: port).holders }.value
                send(.portInUse(port, holders))
            }
        case .exhausted:
            send(.engine(
                .failed(message: "No free network port was found on this Mac.", logTail: "", waitingForRetry: true),
                logTail: ""
            ))
        }
    }

    private func activateOtherInstance() {
        let mine = NSRunningApplication.current
        guard let bundleID = mine.bundleIdentifier,
              let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
              .first(where: { $0.processIdentifier != mine.processIdentifier })
        else {
            return // Held by something we can't bring forward; the S1 card explains it.
        }
        other.activate()
        AppDelegate.terminateFromRunLoop()
    }

    // MARK: - Connection and session

    private func connect(to endpoint: EngineEndpoint, generation: Int) async {
        let host: String
        let connectionSecret: AppSecret
        var owner: ProcessIdentity?

        switch source {
        case .engine:
            host = "127.0.0.1"
            connectionSecret = secret
            guard let guardian = endpoint.guardianPID else { return }
            instanceGuard?.recordProcessGroup(guardian)
            let finding = await Self.findListener(port: endpoint.port, guardianPID: guardian)
            guard generation == flow.generation else { return }
            switch finding {
            case let .ours(identity):
                owner = identity
            case .foreign:
                log("the listener on port \(endpoint.port) is not our backend")
                send(.handshakeFailed(generation: generation))
                return
            case let .unknown(cause):
                log("the owner of port \(endpoint.port) can't be confirmed (\(cause))")
                send(.ownerUnconfirmed(generation: generation))
                return
            }
        case .invalid:
            return
        #if DEBUG
        case let .external(target):
            guard let targetSecret = target.secret else {
                send(.handshakeFailed(generation: generation))
                return
            }
            host = target.host
            connectionSecret = targetSecret
        case .inert:
            return
        #endif
        }

        let makeConnection = { [owner] in
            VerifiedConnection(
                host: host,
                port: endpoint.port,
                secret: connectionSecret,
                expectedOwner: owner,
                ownership: owner == nil ? nil : ListenerOwnership()
            )
        }
        let connection = makeConnection()
        do {
            // Explicitly, before the Keychain is read or anything is asked: `bootstrap` can't tell the cases apart.
            _ = try await connection.verifyForRequest()
        } catch let error as VerifiedConnectionError where error.failedToProveItself {
            send(.handshakeFailed(generation: generation))
            return
        } catch let VerifiedConnectionError.ownerUnknown(_, cause) {
            log("the owner of port \(endpoint.port) can't be confirmed (\(cause))")
            send(.ownerUnconfirmed(generation: generation))
            return
        } catch {
            send(.session(.serverUnreachable(message: "Couldn't reach the video engine."), generation: generation))
            return
        }
        guard generation == flow.generation else {
            await connection.close()
            return
        }

        context.makeConnection = makeConnection
        clientGeneration = generation
        await session.connect(to: APIClient(connection: connection))
    }

    /// The supervisor knows the guardian; the listener is the guardian's child. Looks again unless it is ours: a loaded
    /// Mac can make one `lsof` time out, and treating that as an attack would restart a healthy engine.
    private nonisolated static func findListener(port: UInt16, guardianPID: pid_t) async -> ListenerFinding {
        var finding = ListenerFinding.unknown(.unreadable)
        for attempt in 0 ..< 3 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(300)) }
            let records = (try? LibprocProcessTable().tcpListeners(onPort: port)) ?? [.unreadable]
            finding = BackendListener.classify(records: records, guardianPID: guardianPID, parentOf: parent(of:))
            if case .ours = finding { break }
        }
        return finding
    }

    private nonisolated static func parent(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    private func sessionAnswered(_ outcome: LaunchOutcome) {
        // An engine restart re-asks who we are. The account stopped being "limited" the moment the code was accepted,
        // but the recovery codes are shown only once: keep them up until the user has saved them (AC-206).
        if case .shellAuthenticated = outcome, twoFactor?.isShowingRecoveryCodes == true { return }
        send(.session(outcome, generation: clientGeneration))
    }

    private func openShell(_ me: MeDTO) {
        signInNotice = nil
        router.updatePrincipal(AppPrincipal.from(me: me))
        context.features.open(me)
        Task {
            guard let saved = await session.consumePendingRoute(),
                  let route = DeepLinkParser.parse(string: saved) else { return }
            router.navigate(to: route)
        }
    }

    // MARK: - Reset sign-in

    /// Ask for the Mac password before stopping the engine, so cancelling interrupts nothing (AC-233).
    private func authorizeReset() async {
        switch await LocalUserAuthenticator().authenticate(reason: "reset sign-in for Sentinel Eye") {
        case .authenticated:
            send(.resetAuthorized)
        case .cancelled:
            send(.resetDenied)
        case let .failed(reason):
            signInNotice = reason
            send(.resetDenied)
        }
    }
}

private extension BackendSource {
    var keychain: any KeychainStoring {
        if case let .engine(plan) = self, plan.usesUserKeychain, plan.missingItems.isEmpty { return Keychain() }
        return MemoryKeychain()
    }
}

/// The two log files the app itself opens in the data directory.
enum LaunchLogFile {
    private static let maxBytes: UInt64 = 10 * 1024 * 1024
    private static let tailBytes: UInt64 = 64 * 1024

    /// Called before the engine starts: the backend's output is inherited, so nothing else can rotate it (SPEC 1.4).
    static func rotateIfLarge(_ path: String) {
        let files = FileManager.default
        guard let size = try? files.attributesOfItem(atPath: path)[.size] as? UInt64, size > maxBytes else { return }
        try? files.removeItem(atPath: "\(path).1")
        try? files.moveItem(atPath: path, toPath: "\(path).1")
    }

    static func tail(_ path: String) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return "" }
        try? handle.seek(toOffset: end > tailBytes ? end - tailBytes : 0)
        return String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
    }
}
