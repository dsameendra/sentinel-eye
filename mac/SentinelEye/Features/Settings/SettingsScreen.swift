import SentinelCore
import SwiftUI

struct SettingsScreen: View {
    let context: AppContext

    var body: some View {
        VStack(spacing: 0) {
            PlaceholderScreen(
                title: "Settings",
                symbol: "gearshape",
                identifier: "screen.settings",
                detail: detail
            )
            if showsSigningKey {
                SigningKeyView(context: context)
                    .padding(.bottom, DesignTokens.Spacing.xl)
            }
        }
    }

    private var showsSigningKey: Bool {
        guard case let .settings(tab?) = context.router.currentRoute else { return false }
        return SigningKeyText.placement(for: context.router.principal) == tab
    }

    private var detail: String? {
        guard case let .settings(tab) = context.router.currentRoute else { return nil }
        return tab.map { "Tab: \($0.rawValue)" }
    }
}
