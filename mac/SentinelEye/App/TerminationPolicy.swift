import AppKit
import Foundation
import SentinelCore

/// App-target convenience delegating last-window-closed termination decisions
/// to `SentinelCore.TerminationPolicy`.
enum AppTerminationPolicy {
    static func applicationShouldTerminateAfterLastWindowClosed(
        defaults: UserDefaults = .standard
    ) -> Bool {
        let quit = TerminationPolicy.loadPreference(from: defaults)
        return TerminationPolicy.shouldTerminateAfterLastWindowClosed(quitWhenLastWindowClosed: quit)
    }
}
