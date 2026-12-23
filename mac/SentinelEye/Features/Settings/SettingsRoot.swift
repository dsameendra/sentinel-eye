import SentinelCore
import SwiftUI

/// Content of the Settings window (Cmd-,). The menu item works at any time, so this checks that the shell is open:
/// before sign-in, or while two-factor setup is pending, there is nothing this user may see.
struct SettingsRoot: View {
    let context: AppContext

    var body: some View {
        Group {
            if context.isShellOpen {
                SettingsScreen(context: context)
            } else {
                Text("Sign in to change settings.")
                    .font(.system(size: DesignTokens.Typography.body))
                    .foregroundStyle(Color.sentinelTextMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("settings.signedOut")
            }
        }
        .frame(minWidth: 560, minHeight: 400)
        .background(Color.sentinelGraphiteBg)
        .preferredColorScheme(.dark)
    }
}
