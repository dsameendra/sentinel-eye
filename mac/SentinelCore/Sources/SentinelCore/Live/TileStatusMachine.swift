// The state of one live tile (AC-304, F-164, F-166): status dot, stall reconnect and HD/SD switch timeout. Pure:
// every `Duration` is time since one arbitrary origin, supplied by the caller. The thresholds mirror web/js/tile.js,
// except "live", which AC-304 sets at 6 s (the web shows "wait" after 2.5 s).

public enum TileStatus: String, Equatable, Sendable {
    case live, wait, off
}

public enum TileQuality: String, Equatable, Sendable {
    case sd, hd

    public var badge: String { self == .hd ? "HD" : "SD" }
    public var loadingText: String { "Loading \(badge)…" }
}

public enum TileAction: Equatable, Sendable {
    /// Restart the current stream.
    case reconnect
    /// Give up on the pending stream of this quality, keep the current one.
    case dropUpgrade(TileQuality)
}

public struct TileStatusMachine: Sendable {
    private static let liveWindow: Duration = .seconds(6)
    private static let offAge: Duration = .seconds(8)
    private static let stallReconnect: Duration = .seconds(12)
    private static let upgradeTimeout: Duration = .seconds(30)

    /// The stream on screen.
    public private(set) var quality: TileQuality
    /// An HD/SD switch that has no picture yet.
    public private(set) var pendingQuality: TileQuality?

    private var born: Duration
    private var lastMove: Duration?
    private var lastReconnect: Duration
    private var pendingSince: Duration
    /// The decoder was rebuilt and has not delivered a picture since.
    private var decoderWaiting = false

    public init(quality: TileQuality, now: Duration) {
        self.quality = quality
        born = now
        lastReconnect = now
        pendingSince = now
    }

    public static func status(now: Duration, lastMove: Duration?, born: Duration) -> TileStatus {
        if let lastMove, now - lastMove <= liveWindow { return .live }
        return now - born > offAge ? .off : .wait
    }

    public static func upgradeFailedMessage(camera: String?, quality: TileQuality) -> String {
        let name = camera.flatMap { $0.isEmpty ? nil : $0 } ?? "Camera"
        return "\(name): the \(quality.badge) stream could not be started. Keeping the current stream."
    }

    public func status(now: Duration) -> TileStatus {
        let status = Self.status(now: now, lastMove: lastMove, born: born)
        return status == .live && decoderWaiting ? .wait : status
    }

    public mutating func frameAdvanced(now: Duration) {
        lastMove = now
        decoderWaiting = false
    }

    public mutating func decoderRestarted() {
        decoderWaiting = true
    }

    public mutating func tick(now: Duration) -> [TileAction] {
        var actions: [TileAction] = []
        if let pending = pendingQuality, now - pendingSince > Self.upgradeTimeout {
            pendingQuality = nil
            actions.append(.dropUpgrade(pending))
        }
        if status(now: now) != .live, now - (lastMove ?? born) > Self.stallReconnect,
           now - lastReconnect > Self.stallReconnect {
            lastReconnect = now
            actions.append(.reconnect)
        }
        return actions
    }

    public mutating func streamReconnected(now: Duration) {
        lastReconnect = now
    }

    /// After system wake: every stream is suspect, also one that still looks live.
    public mutating func resume(now: Duration) -> [TileAction] {
        lastReconnect = now
        return [.reconnect]
    }

    /// The app became active. A live stream kept running meanwhile and is left alone.
    public mutating func appActivated(now: Duration) -> [TileAction] {
        status(now: now) == .live ? [] : resume(now: now)
    }

    public mutating func requestQuality(_ quality: TileQuality, now: Duration) {
        if quality == self.quality {
            pendingQuality = nil
        } else if quality != pendingQuality {
            pendingQuality = quality
            pendingSince = now
        }
    }

    public mutating func pendingStreamAdvanced(now: Duration) {
        guard let pending = pendingQuality else { return }
        quality = pending
        pendingQuality = nil
        born = pendingSince
        lastReconnect = pendingSince
        frameAdvanced(now: now)
    }
}
