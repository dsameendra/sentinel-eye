// How a screen says that its times are the recorder's and not this Mac's (AC-811, M-042). When the two offsets agree
// there is nothing to say.

import SentinelCore
import SwiftUI

private func formatted(_ instant: Date, offsetMinutes: Int) -> FormattedRecorderTime? {
    TimeFormat.formatDateTime(instant, recorderOffsetMinutes: offsetMinutes, macTimeZone: .current)
}

/// The visible "Recorder time, UTC+05:30" above a list of times.
struct RecorderZoneTag: View {
    let instant: Date
    let offsetMinutes: Int

    var body: some View {
        if let tag = formatted(instant, offsetMinutes: offsetMinutes)?.zoneTag {
            Text(tag)
                .font(.system(size: DesignTokens.Typography.micro, weight: .semibold))
                .foregroundStyle(Color.sentinelTextMuted)
                .accessibilityIdentifier("recorderZoneTag")
        }
    }
}

extension View {
    /// The Mac-local equivalent of one recorder time, as its tooltip and VoiceOver hint.
    @ViewBuilder
    func recorderTime(_ isoInstant: String?, offsetMinutes: Int?) -> some View {
        if let instant = isoInstant.flatMap(TimeFormat.parseISO8601), let offsetMinutes,
           let time = formatted(instant, offsetMinutes: offsetMinutes),
           let tag = time.zoneTag, let local = time.macLocalEquivalent
        {
            let note = "\(tag): \(time.text). On this Mac: \(local)"
            help(note).accessibilityHint(note)
        } else {
            self
        }
    }
}
