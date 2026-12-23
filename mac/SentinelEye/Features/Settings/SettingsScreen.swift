import SwiftUI

struct SettingsScreen: View {
    let context: AppContext

    var body: some View {
        PlaceholderScreen(
            title: "Settings",
            symbol: "gearshape",
            identifier: "screen.settings",
            detail: detail
        )
    }

    private var detail: String? {
        guard case let .settings(tab) = context.router.currentRoute else { return nil }
        return tab.map { "Tab: \($0.rawValue)" }
    }
}
