import Foundation

/// Status of the app's launch-at-login registration, mirroring the states
/// exposed by macOS `SMAppService` without importing `ServiceManagement`.
public enum LoginItemStatus: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

/// Injectable abstraction over the system login-item service so tests can
/// exercise `LoginItemController` without mutating real login items.
public protocol LoginItemServiceProtocol: AnyObject, Sendable {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
}

/// Coordinates launch-at-login state, user actions, approval guidance, and
/// error reporting for Settings UI.
@MainActor
public final class LoginItemController {
    public private(set) var status: LoginItemStatus
    public private(set) var lastError: String?

    private let service: any LoginItemServiceProtocol

    public var isEnabled: Bool {
        status == .enabled
    }

    public var requiresApproval: Bool {
        status == .requiresApproval
    }

    public var guidanceMessage: String? {
        switch status {
        case .notRegistered, .enabled:
            return nil
        case .requiresApproval:
            return "Sentinel Eye requires approval in System Settings > General > Login Items to launch at login."
        case .notFound:
            return "Login item not found. Move Sentinel Eye to the Applications folder and try again."
        }
    }

    public init(service: any LoginItemServiceProtocol) {
        self.service = service
        self.status = service.status
        self.lastError = nil
    }

    public func refresh() {
        status = service.status
        lastError = nil
    }

    public func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        status = service.status
    }
}

/// Action taken when the user closes the last application window.
public enum LastWindowClosedAction: Equatable, Sendable {
    case keepRunning
    case quit
}

/// Policy and preference persistence for last-window-closed termination
/// behavior (AC-816, RA-12).
public enum TerminationPolicy {
    public static let preferenceKey: String = "quitWhenLastWindowClosed"
    public static let defaultQuitWhenLastWindowClosed: Bool = false
    public static let preferenceDescription: String =
        "When off, closing the last window keeps Sentinel Eye running in the Dock. Notifications work only while Sentinel Eye is running."

    public static func shouldTerminateAfterLastWindowClosed(
        quitWhenLastWindowClosed: Bool = defaultQuitWhenLastWindowClosed
    ) -> Bool {
        quitWhenLastWindowClosed
    }

    public static func actionOnLastWindowClosed(
        quitWhenLastWindowClosed: Bool = defaultQuitWhenLastWindowClosed
    ) -> LastWindowClosedAction {
        quitWhenLastWindowClosed ? .quit : .keepRunning
    }

    public static func loadPreference(from defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: preferenceKey) != nil else {
            return defaultQuitWhenLastWindowClosed
        }
        return defaults.bool(forKey: preferenceKey)
    }

    public static func savePreference(_ quitWhenLastWindowClosed: Bool, to defaults: UserDefaults) {
        defaults.set(quitWhenLastWindowClosed, forKey: preferenceKey)
    }
}
