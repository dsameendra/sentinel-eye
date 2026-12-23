// Scene identifiers and window configuration helpers for Sentinel Eye for macOS.

import SwiftUI

/// Stable window identifiers used by SwiftUI scenes and deep-link dispatch.
public enum AppWindowID {
    public static let main = "sentinel.main"
    public static let shortcuts = "sentinel.shortcuts"
}

/// Reusable main window group configuration hosting the app shell.
public struct MainWindowScene<Content: View>: Scene {
    private let router: Router
    private let content: Content

    public init(router: Router, @ViewBuilder content: () -> Content) {
        self.router = router
        self.content = content()
    }

    public var body: some Scene {
        WindowGroup("Sentinel Eye", id: AppWindowID.main) {
            content
                .frame(minWidth: 960, minHeight: 600)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    router.openDeepLink(url)
                }
        }
        .defaultSize(width: 1280, height: 800)
    }
}
