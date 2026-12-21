// Reusable pill button styles backed by DesignTokens.

import SentinelCore
import SwiftUI

public struct SentinelPrimaryButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: DesignTokens.Typography.body, weight: .semibold))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.sentinelAccentBlue.opacity(configuration.isPressed ? 0.85 : 1.0))
            )
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
    }
}

public struct SentinelSecondaryButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: DesignTokens.Typography.body, weight: .semibold))
            .foregroundStyle(Color.sentinelTextPrimary)
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.sentinelGraphitePanel2.opacity(configuration.isPressed ? 0.85 : 1.0))
            )
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
    }
}

public struct SentinelGhostButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: DesignTokens.Typography.body, weight: .semibold))
            .foregroundStyle(configuration.isPressed ? Color.sentinelTextPrimary : Color.sentinelTextMuted)
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(
                Capsule(style: .continuous)
                    .fill(configuration.isPressed ? Color.sentinelGraphitePanel2 : Color.clear)
            )
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
    }
}
