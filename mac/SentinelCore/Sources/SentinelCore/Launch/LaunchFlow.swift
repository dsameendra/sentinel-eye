// Pure launch-phase state machine for the app composition root (SPEC section 4, S1-S4).
//
// It combines three independent facts, because a flat list of phases cannot express "the engine restarts while the
// shell stays on screen": what the engine is doing, what the session is, and what blocks the launch. `screen` derives
// the one thing to show. The app target executes the returned effects and feeds the results back as events.

import Foundation

/// A backend that answered as healthy. `guardianPID` is nil for the Debug-only external backend, which no supervisor owns.
public struct EngineEndpoint: Equatable, Sendable {
    public let port: UInt16
    public let guardianPID: pid_t?

    public init(port: UInt16, guardianPID: pid_t?) {
        self.port = port
        self.guardianPID = guardianPID
    }
}

public struct LaunchFailure: Equatable, Sendable {
    public static let cantStartTitle = "Can't start the video engine"

    public let title: String
    public let message: String
    public let logTail: String

    public init(title: String, message: String, logTail: String = "") {
        self.title = title
        self.message = message
        self.logTail = logTail
    }

    static func notOurEngine(port: UInt16, message: String, logTail: String = "") -> LaunchFailure {
        LaunchFailure(
            title: "This isn't the Sentinel Eye video engine on port \(port)",
            message: message,
            logTail: logTail
        )
    }
}

public enum LaunchProgress: Equatable, Sendable {
    case checking
    case engine
    case connecting
    case stoppingForReset
}

public enum LaunchScreen: Equatable, Sendable {
    case starting(LaunchProgress)
    case foreignBackend([ForeignBackendFinding], StartAnywayPolicy)
    case alreadyRunning
    case portInUse(UInt16, [PortHolder])
    case failed(LaunchFailure)
    case engineStopped
    case signIn
    case forcedTwoFactor
    case resetSignIn
    case shell(MeDTO)
}

public enum LaunchEvent: Equatable, Sendable {
    case begin
    case externalBackend(port: UInt16)
    case preflightPassed
    case preflightFailed(String)
    case foreignBackend([ForeignBackendFinding], StartAnywayPolicy)
    case startAnywayConfirmed
    case alreadyRunning
    case portInUse(UInt16, [PortHolder])
    case engine(SupervisorState, logTail: String)
    case handshakeFailed(generation: Int)
    /// The port's owner couldn't be read, or nobody listens. Refused, but no sign of an attack.
    case ownerUnconfirmed(generation: Int)
    case session(LaunchOutcome, generation: Int)
    case retry
    case stopEngineRequested
    case signInRequested
    case signInCancelled
    case resetRequested
    case resetAuthorized
    case resetDenied
    case engineStoppedForReset
    case engineStoppedForRetry
    case resetFinished
}

public enum LaunchEffect: Equatable, Sendable {
    /// Bundle check, data directory, lock and orphan sweep, foreign-backend probe, in that order (AC-103, AC-108).
    case runPreflight
    case startEngine
    case stopEngine
    case activateOtherInstance
    /// Verify the backend, then ask it who we are. Answers must carry `generation` back.
    case connect(EngineEndpoint, generation: Int)
    case reportSecurityFailure(port: UInt16)
    case openShell(MeDTO)
    case closeShell
    case beginTwoFactor
    case authorizeReset
    case stopEngineForReset
    /// Stop the engine and answer `.engineStoppedForRetry` once its processes are gone.
    case stopEngineForRetry
}

public struct LaunchFlow: Equatable, Sendable {
    private enum Block: Equatable, Sendable {
        case foreignBackend([ForeignBackendFinding], StartAnywayPolicy)
        case alreadyRunning
        case portInUse(UInt16, [PortHolder])
        case failed(LaunchFailure, reconnect: Bool)
        case ownerUnconfirmed(LaunchFailure)
        case engineStopped
    }

    private enum Engine: Equatable, Sendable {
        case idle
        case checking
        case starting
        case up(EngineEndpoint)
    }

    private enum Session: Equatable, Sendable {
        case none
        /// `returnTo` is the trusted-network session the user stepped out of, so Cancel can go back to it.
        case signIn(returnTo: MeDTO?)
        case forcedTwoFactor
        case shell(MeDTO)
    }

    private enum Reset: Equatable, Sendable {
        case none
        case authorizing
        case stopping
        case ready
    }

    /// Rises whenever the backend an answer could belong to changes, so late answers from an old one are dropped.
    public private(set) var generation = 0

    private var block: Block?
    private var engine: Engine = .idle
    private var session: Session = .none
    private var reset: Reset = .none
    private var refusedPort: UInt16?
    /// From the first start until a stop was confirmed. A failed or stopped engine can still have dying processes,
    /// and two backends must never share the data directory.
    private var engineMayRun = false
    private var isStoppingForRetry = false

    public init() {}

    // MARK: - Derived state

    public var screen: LaunchScreen {
        switch reset {
        case .stopping: return .starting(.stoppingForReset)
        case .ready: return .resetSignIn
        case .none, .authorizing: break
        }
        switch block {
        case let .foreignBackend(findings, policy): return .foreignBackend(findings, policy)
        case .alreadyRunning: return .alreadyRunning
        case let .portInUse(port, holders): return .portInUse(port, holders)
        case let .failed(failure, _), let .ownerUnconfirmed(failure): return .failed(failure)
        case .engineStopped: return .engineStopped
        case nil: break
        }
        switch session {
        case let .shell(me): return .shell(me)
        case .signIn: return .signIn
        case .forcedTwoFactor: return .forcedTwoFactor
        case .none: break
        }
        switch engine {
        case .idle, .checking: return .starting(.checking)
        case .starting: return .starting(.engine)
        case .up: return .starting(.connecting)
        }
    }

    /// The "Restarting video engine" overlay: the engine is down but there is content to keep on screen (SPEC 4.0).
    public var isRestarting: Bool {
        guard block == nil, reset == .none || reset == .authorizing, session != .none else { return false }
        if case .up = engine { return false }
        return true
    }

    public var canCancelSignIn: Bool {
        if case let .signIn(returnTo) = session { return returnTo != nil }
        return false
    }

    /// Reset needs an engine we can stop and restart, so it is not offered for the Debug external backend.
    public var canResetSignIn: Bool {
        guard reset == .none, screen == .signIn, case let .up(endpoint) = engine else { return false }
        return endpoint.guardianPID != nil
    }

    // MARK: - Transitions

    public mutating func handle(_ event: LaunchEvent) -> [LaunchEffect] {
        switch event {
        case .begin:
            guard engine == .idle, block == nil else { return [] }
            return runPreflight()

        case let .externalBackend(port):
            guard engine == .checking else { return [] }
            return connect(to: EngineEndpoint(port: port, guardianPID: nil))

        case .preflightPassed:
            guard engine == .checking, !isStoppingForRetry else { return [] }
            return startEngine()

        case let .preflightFailed(message):
            guard engine == .checking else { return [] }
            engine = .idle
            block = .failed(LaunchFailure(title: LaunchFailure.cantStartTitle, message: message), reconnect: false)
            return []

        case let .foreignBackend(findings, policy):
            guard engine == .checking else { return [] }
            engine = .idle
            block = .foreignBackend(findings, policy)
            return []

        case .startAnywayConfirmed:
            guard case .foreignBackend = block else { return [] }
            return startEngine()

        case .alreadyRunning:
            guard engine == .checking else { return [] }
            engine = .idle
            block = .alreadyRunning
            return [.activateOtherInstance]

        case let .portInUse(port, holders):
            guard engine == .starting else { return [] }
            engineWentDown(.idle)
            session = .none
            block = .portInUse(port, holders)
            return []

        case let .engine(state, logTail):
            return handleEngine(state, logTail: logTail)

        case let .handshakeFailed(answered):
            return handleHandshakeFailure(generation: answered)

        case let .ownerUnconfirmed(answered):
            guard answered == generation, case let .up(endpoint) = engine else { return [] }
            let wasInShell = if case .shell = session { true } else { false }
            session = .none
            block = .ownerUnconfirmed(LaunchFailure(
                title: "Can't confirm the video engine",
                message: "macOS didn't say which app is using port \(endpoint.port), so nothing was sent to it. Try again."
            ))
            return wasInShell ? [.closeShell] : []

        case let .session(outcome, answered):
            guard answered == generation, case .up = engine, reset == .none || reset == .authorizing else { return [] }
            return handleSession(outcome)

        case .retry:
            return handleRetry()

        case .stopEngineRequested:
            guard engine != .idle else { return [] }
            return [.stopEngine]

        case .signInRequested:
            guard block == nil, case let .shell(me) = session, me.via == "bypass" else { return [] }
            session = .signIn(returnTo: me)
            return []

        case .signInCancelled:
            guard case let .signIn(returnTo) = session, let me = returnTo else { return [] }
            session = .shell(me)
            return [.openShell(me)]

        case .resetRequested:
            guard canResetSignIn else { return [] }
            reset = .authorizing
            return [.authorizeReset]

        case .resetDenied:
            if reset == .authorizing { reset = .none }
            return []

        case .resetAuthorized:
            guard reset == .authorizing else { return [] }
            reset = .stopping
            engineWentDown(.idle)
            session = .none
            return [.stopEngineForReset]

        case .engineStoppedForReset:
            if reset == .stopping {
                reset = .ready
                engineMayRun = false
            }
            return []

        case .engineStoppedForRetry:
            guard isStoppingForRetry else { return [] }
            isStoppingForRetry = false
            engineMayRun = false
            return [.runPreflight]

        case .resetFinished:
            guard reset == .ready else { return [] }
            reset = .none
            return startEngine()
        }
    }

    // MARK: - Helpers

    private mutating func runPreflight() -> [LaunchEffect] {
        block = nil
        session = .none
        refusedPort = nil
        engineWentDown(.checking)
        guard engineMayRun else { return [.runPreflight] }
        isStoppingForRetry = true
        return [.stopEngineForRetry]
    }

    private mutating func startEngine() -> [LaunchEffect] {
        block = nil
        engine = .starting
        engineMayRun = true
        return [.startEngine]
    }

    private mutating func connect(to endpoint: EngineEndpoint) -> [LaunchEffect] {
        engine = .up(endpoint)
        generation += 1
        return [.connect(endpoint, generation: generation)]
    }

    private mutating func engineWentDown(_ next: Engine) {
        engine = next
        generation += 1
    }

    private mutating func handleEngine(_ state: SupervisorState, logTail: String) -> [LaunchEffect] {
        // During a reset the app itself stopped the engine; its state changes are not news.
        guard reset == .none || reset == .authorizing else { return [] }
        // Nor is anything it says before we asked for it: a late `.healthy` must not replace what the check found.
        guard engine != .checking, engine != .idle else { return [] }

        switch state {
        case .idle:
            return []

        case let .healthy(port, pid):
            // Republished on every probe. A respawn always passes through .starting first, so the port is enough here.
            if case let .up(current) = engine, current.port == port { return [] }
            return connect(to: EngineEndpoint(port: port, guardianPID: pid))

        case .starting, .restarting:
            if engine != .starting { engineWentDown(.starting) }
            switch block {
            case .failed(_, reconnect: true), .ownerUnconfirmed: block = nil
            default: break
            }
            return []

        case let .failed(message, stateTail, _):
            engineWentDown(.idle)
            session = .none
            reset = .none
            let tail = logTail.isEmpty ? stateTail : logTail
            let failure = refusedPort.map { LaunchFailure.notOurEngine(port: $0, message: message, logTail: tail) }
                ?? LaunchFailure(title: LaunchFailure.cantStartTitle, message: message, logTail: tail)
            block = .failed(failure, reconnect: false)
            return []

        case .stopped:
            engineWentDown(.idle)
            session = .none
            reset = .none
            block = .engineStopped
            return []
        }
    }

    private mutating func handleHandshakeFailure(generation answered: Int) -> [LaunchEffect] {
        guard answered == generation, case let .up(endpoint) = engine else { return [] }
        refusedPort = endpoint.port
        if endpoint.guardianPID == nil {
            engineWentDown(.idle)
            session = .none
            block = .failed(
                .notOurEngine(port: endpoint.port, message: "Nothing was sent to it. Quit it or try again."),
                reconnect: false
            )
            return []
        }
        engineWentDown(.starting)
        return [.reportSecurityFailure(port: endpoint.port)]
    }

    private mutating func handleSession(_ outcome: LaunchOutcome) -> [LaunchEffect] {
        refusedPort = nil
        var effects: [LaunchEffect] = []
        let wasInShell: Bool
        if case .shell = session { wasInShell = true } else { wasInShell = false }

        switch outcome {
        case let .shellSignInOff(me), let .shellAuthenticated(me):
            block = nil
            session = .shell(me)
            return [.openShell(me)]

        case .signIn:
            block = nil
            if wasInShell { effects.append(.closeShell) }
            session = .signIn(returnTo: nil)

        case .forceTwoFactor:
            block = nil
            guard session != .forcedTwoFactor else { return [] }
            if wasInShell { effects.append(.closeShell) }
            session = .forcedTwoFactor
            effects.append(.beginTwoFactor)

        case .backendRejectedApp:
            if wasInShell { effects.append(.closeShell) }
            session = .none
            block = .failed(
                LaunchFailure(
                    title: "This backend isn't accepting this app",
                    message: "The video engine answered but didn't recognise Sentinel Eye. Try again, or quit and reopen the app."
                ),
                reconnect: false
            )

        case let .serverUnreachable(message):
            if wasInShell { effects.append(.closeShell) }
            session = .none
            block = .failed(LaunchFailure(title: "Can't reach the server", message: message), reconnect: true)
        }
        return effects
    }

    private mutating func handleRetry() -> [LaunchEffect] {
        guard let current = block else { return [] }
        if case .failed(_, reconnect: true) = current, case let .up(endpoint) = engine {
            block = nil
            return connect(to: endpoint)
        }
        return runPreflight()
    }
}
