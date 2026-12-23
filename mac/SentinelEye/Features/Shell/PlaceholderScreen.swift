// Stands in for a destination that has no screen yet. It says so, rather than showing invented content.

import SentinelCore
import SwiftUI

struct PlaceholderScreen: View {
    let title: String
    let symbol: String
    let identifier: String
    var detail: String?

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: symbol)
                .font(.system(size: 32))
                .foregroundStyle(Color.sentinelTextMuted)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: DesignTokens.Typography.title, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
            if let detail {
                Text(detail)
                    .font(.system(size: DesignTokens.Typography.body))
                    .foregroundStyle(Color.sentinelTextPrimary)
                    .accessibilityIdentifier("\(identifier).detail")
            }
            Text("This screen isn't built yet. Use the web dashboard for now.")
                .font(.system(size: DesignTokens.Typography.body))
                .foregroundStyle(Color.sentinelTextMuted)
                .multilineTextAlignment(.center)
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}
