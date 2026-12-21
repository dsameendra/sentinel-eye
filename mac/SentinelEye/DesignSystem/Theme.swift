// SwiftUI Color helpers backed by SentinelCore DesignTokens.

import SentinelCore
import SwiftUI

public extension Color {
    init(designColor: DesignColor) {
        self.init(.sRGB, red: designColor.r, green: designColor.g, blue: designColor.b, opacity: designColor.a)
    }

    static let sentinelAccentBlue = Color(designColor: DesignTokens.accentBlue)
    static let sentinelAccentBlueText = Color(designColor: DesignTokens.accentBlueText)
    static let sentinelLiveRed = Color(designColor: DesignTokens.liveRed)
    static let sentinelArmedGreen = Color(designColor: DesignTokens.armedGreen)
    static let sentinelTamperPurple = Color(designColor: DesignTokens.tamperPurple)
    static let sentinelGraphiteBg = Color(designColor: DesignTokens.graphiteBg)
    static let sentinelGraphitePanel = Color(designColor: DesignTokens.graphitePanel)
    static let sentinelGraphitePanel2 = Color(designColor: DesignTokens.graphitePanel2)
    static let sentinelVideoTile = Color(designColor: DesignTokens.videoTile)
    static let sentinelTextPrimary = Color(designColor: DesignTokens.textPrimary)
    static let sentinelTextMuted = Color(designColor: DesignTokens.textMuted)
}
