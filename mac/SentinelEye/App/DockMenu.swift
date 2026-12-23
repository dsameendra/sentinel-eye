// The Dock icon's menu (AC-515, M-037). What it offers comes from `DockMenuContent`; before the shell is open there
// is nothing to offer.

import AppKit
import SentinelCore

@MainActor
enum DockMenu {
    static func make(context: AppContext, showMainWindow: @escaping @MainActor () -> Void) -> NSMenu? {
        guard context.isShellOpen else { return nil }
        let router = context.router
        let menu = NSMenu()
        // Otherwise AppKit enables every item that has a target, the viewer's locked ones included.
        menu.autoenablesItems = false
        for item in DockMenuContent.items(for: router.principal) {
            let entry = DockMenuEntry(title: item.title) {
                showMainWindow()
                if let destination = item.destination { router.selectDestination(destination) }
            }
            entry.isEnabled = item.isEnabled
            entry.toolTip = item.tooltip
            menu.addItem(entry)
        }
        return menu
    }

    /// One router drives one window, so this brings that window forward, or opens it again once it was closed.
    static func showMainWindow(open: (() -> Void)?) {
        NSApp.activate()
        let existing = NSApp.windows.first {
            ($0.identifier?.rawValue.hasPrefix(AppWindowID.main) ?? false) && ($0.isVisible || $0.isMiniaturized)
        }
        guard let existing else {
            open?()
            return
        }
        existing.deminiaturize(nil)
        existing.makeKeyAndOrderFront(nil)
    }
}

/// A menu item that carries what it does.
final class DockMenuEntry: NSMenuItem {
    private let run: @MainActor () -> Void

    init(title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire(_:)), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    @MainActor @objc private func fire(_: Any?) {
        run()
    }
}
