// VoiceOver announcement helper for Sentinel Eye for macOS.

import AppKit
import Foundation

@MainActor
public enum VoiceOverHelpers {
    public static func announce(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .medium
    ) {
        guard !message.isEmpty else { return }
        let userInfo: [NSAccessibility.NotificationUserInfoKey: Any] = [
            .announcement: message,
            .priority: priority.rawValue,
        ]
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: userInfo
        )
    }
}
