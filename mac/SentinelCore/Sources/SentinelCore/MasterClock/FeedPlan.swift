// Pure feed-regulation planner for frame-locked playback (port of feedPlan in web/js/masterclock.js).
import Foundation

public enum FeedPlan {
    private static let niceSpeeds = ["0.125", "0.25", "0.5", "1", "2", "4", "8", "16"]

    public struct State: Equatable, Sendable {
        public var hold: Bool
        public var scale: String?

        public init(hold: Bool, scale: String?) {
            self.hold = hold
            self.scale = scale
        }
    }

    public struct Options: Equatable, Sendable {
        public var speed: Double
        public var maxSpeed: String
        public var bytes: Int

        public init(speed: Double, maxSpeed: String, bytes: Int = 0) {
            self.speed = speed
            self.maxSpeed = maxSpeed
            self.bytes = bytes
        }
    }

    public struct Decision: Equatable, Sendable {
        public var hold: Bool
        public var scale: String

        public init(hold: Bool, scale: String) {
            self.hold = hold
            self.scale = scale
        }
    }

    /// The slowest nice speed `>= x` (capped at the fastest).
    public static func niceAtLeast(_ x: Double) -> String {
        niceSpeeds.first { (Double($0) ?? 0) >= x - 1e-9 } ?? niceSpeeds[niceSpeeds.count - 1]
    }

    /// The fastest nice speed `<= x` (at least the slowest).
    public static func niceAtMost(_ x: Double) -> String {
        niceSpeeds.reversed().first { (Double($0) ?? 0) <= x + 1e-9 } ?? niceSpeeds[0]
    }

    /// Recorder feed speed budget for the number of active panes: 1 -> 16, 2 -> 8, 3+ -> 4.
    public static func maxSpeedFor(panes: Int) -> String {
        if panes <= 1 { return "16" }
        if panes == 2 { return "8" }
        return "4"
    }

    /// Decides whether to hold the pane's feed and at what scale to request media.
    /// When already holding, stays held until `aheadWall` falls strictly below `resumeBelow`.
    public static func plan(_ aheadWall: Double, _ current: State, _ options: Options) -> Decision {
        let boost = niceAtMost(Double(options.maxSpeed) ?? 1.0)
        let boostVal = Double(boost) ?? 1.0
        let playSpeed = options.speed == 0 ? 1.0 : options.speed
        let steady = niceAtMost(min(boostVal, max(1.0, 2.0 * playSpeed)))
        let steadyVal = Double(steady) ?? 1.0

        var scale = current.scale
        if aheadWall < FeedConstants.boostBelow {
            scale = boost
        } else if aheadWall > FeedConstants.steadyAbove || scale == nil {
            scale = steady
        }

        let resolvedScale: String
        let currentVal = Double(scale ?? steady) ?? steadyVal
        if currentVal > boostVal {
            resolvedScale = boost
        } else if currentVal < steadyVal {
            resolvedScale = steady
        } else {
            resolvedScale = scale ?? steady
        }

        let hold = options.bytes > FeedConstants.maxBytes
            || (current.hold ? aheadWall >= FeedConstants.resumeBelow : aheadWall > FeedConstants.holdAbove)
        return Decision(hold: hold, scale: resolvedScale)
    }
}
