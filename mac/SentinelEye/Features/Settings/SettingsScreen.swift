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

    /// There are no tabs yet, so the key is on the one screen there is. U-51 moves it to the tab
    /// `SigningKeyText.placement` names (Status for an admin, This device for an operator).
    private var showsSigningKey: Bool {
        SigningKeyText.placement(for: context.router.principal) != nil
    }

    private var detail: String? {
        guard case let .settings(tab) = context.router.currentRoute else { return nil }
        return tab.map { "Tab: \($0.rawValue)" }
    }
}
