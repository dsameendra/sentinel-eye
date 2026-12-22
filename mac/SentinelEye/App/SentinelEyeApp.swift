import SwiftUI

@main
struct SentinelEyeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MainWindowScene(router: appDelegate.model.router) {
            RootView(model: appDelegate.model)
        }
        .commands {
            // One router drives one window; a second window would mirror it.
            CommandGroup(replacing: .newItem) {}
        }
    }
}
