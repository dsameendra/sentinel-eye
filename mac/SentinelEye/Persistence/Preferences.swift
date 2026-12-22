import Foundation
import SentinelCore

/// App-target wrapper exposing the shared `UserDefaults.standard`-backed ``PreferenceStore``.
@MainActor
public enum AppPreferences {
    public static let shared = PreferenceStore(defaults: .standard)
}
