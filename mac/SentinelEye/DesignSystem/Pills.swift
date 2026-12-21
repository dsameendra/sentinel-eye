// Reusable status pill backed by DesignTokens.

import SentinelCore
import SwiftUI

public struct StatusPill: View {
    private let text: String
    private let foreground: Color
    private let background: Color

    public init(
        _ text: String,
        foreground: Color = .sentinelTextMuted,
        background: Color = .sentinelGraphitePanel2
    ) {
        self.text = text
        self.foreground = foreground
        self.background = background
    }

    public var body: some View {
        Text(text)
            .font(.system(size: DesignTokens.Typography.micro, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(foreground)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule(style: .continuous).fill(background))
    }
}
