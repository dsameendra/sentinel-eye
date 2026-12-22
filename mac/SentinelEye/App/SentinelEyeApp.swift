import SwiftUI

@main
struct SentinelEyeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MainWindowScene(router: appDelegate.model.router) {
            RootView(model: appDelegate.model)
        }
        .commands {
            SentinelCommands()
        }

        Settings {
            SettingsRoot(context: appDelegate.model.context)
        }

        Window("Keyboard Shortcuts", id: AppWindowID.shortcuts) {
            KeyboardShortcutsView()
                .preferredColorScheme(.dark)
        }
        .commandsRemoved() // It is opened from the Help menu, not listed under Window as well.
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}
