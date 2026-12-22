// Every menu command the app adds or removes. Later units extend this file, not SentinelEyeApp.

import SwiftUI

struct SentinelCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // One router drives one window; a second window would mirror it.
        CommandGroup(replacing: .newItem) {}
        // The standard item calls `terminate` directly; see AppDelegate.quit().
        CommandGroup(replacing: .appTermination) {
            Button("Quit Sentinel Eye") {
                AppDelegate.quit()
            }
            .keyboardShortcut("q")
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") {
                openWindow(id: AppWindowID.shortcuts)
            }
        }
    }
}
