import SwiftUI

/// Content of the Keyboard Shortcuts window (Help menu).
struct KeyboardShortcutsView: View {
    var body: some View {
        PlaceholderScreen(
            title: "Keyboard Shortcuts",
            symbol: "keyboard",
            identifier: "screen.shortcuts"
        )
        .frame(minWidth: 420, minHeight: 320)
    }
}
