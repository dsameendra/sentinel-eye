// The time shown on a playback pane (U-40, AC-406, F-083). It is made only from the server's own frame time and
// `time_source`: the app never fetches or applies a calibration itself (X-001).
import Foundation

public struct TimeLabel: Equatable, Sendable {
    public static let approximateExplanation =
        "Approximate time \u{2014} no clock calibration covers when this was recorded. The clock in the picture is the reference."

    /// "HH:mm:ss" in recorder time, with a leading "≈ " when approximate.
    public let text: String
    public let isApproximate: Bool

    /// Tooltip and VoiceOver value; nil when the time is exact.
    public var explanation: String? { isApproximate ? Self.approximateExplanation : nil }

    /// nil (show a waiting state, never a guess) without a usable recorder offset, a segment note or a finite time.
    public init?(frameTime: Double, segment: PlaybackSegment?, utcOffsetMinutes: Int?) {
        guard let segment, let offset = utcOffsetMinutes, TimeFormat.isValidOffset(minutes: offset),
              PlaybackFrameParser.isUsableTime(frameTime) else { return nil }
        let parts = TimeFormat.parts(fromEpoch: frameTime.rounded(.down), offsetMinutes: offset)
        let clock = String(format: "%02d:%02d:%02d", parts.hour, parts.minute, parts.second)
        // exact only when the server says so: a source this build does not know is not a calibration
        isApproximate = segment.timeSource != "calibration" || segment.approx
        text = isApproximate ? "\u{2248} \(clock)" : clock
    }
}
