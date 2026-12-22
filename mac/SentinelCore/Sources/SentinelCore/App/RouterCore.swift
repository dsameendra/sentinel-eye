// Typed navigation routes, deep-link parsing, role matrix, account menu variants,
// and unsaved-changes guard for the Sentinel Eye macOS shell.

import Foundation

/// Top-level navigation destinations in the macOS sidebar shell.
public enum NavDestination: String, CaseIterable, Equatable, Hashable, Sendable {
    case live
    case playback
    case events
    case settings
    case account
}

/// Settings sub-tabs matching the web UI and macOS-specific local preferences.
public enum SettingsTab: String, CaseIterable, Equatable, Hashable, Sendable {
    case recorder
    case cameras
    case display
    case channelZero = "channel-zero"
    case enhancement
    case status
    case security
    case thisMac = "this-mac"
    case thisDevice = "this-device"
    case account

    public var isAdminOnly: Bool {
        switch self {
        case .recorder, .cameras, .display, .channelZero, .enhancement, .status, .security:
            return true
        case .thisMac, .thisDevice, .account:
            return false
        }
    }

    public static func parse(_ raw: String) -> SettingsTab? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return SettingsTab(rawValue: normalized)
    }
}

/// Strongly typed application route with round-trip `sentinel://` URL and `#/` hash formatting.
public enum AppRoute: Equatable, Hashable, Sendable {
    case live(cameraID: String?)
    case playback(cameraID: String?, epochSeconds: Int?)
    case events
    case settings(tab: SettingsTab?)
    case account

    public var destination: NavDestination {
        switch self {
        case .live: return .live
        case .playback: return .playback
        case .events: return .events
        case .settings: return .settings
        case .account: return .account
        }
    }

    public var isRoot: Bool {
        switch self {
        case let .live(cameraID):
            return cameraID == nil
        case let .playback(cameraID, epochSeconds):
            return cameraID == nil && epochSeconds == nil
        case .events:
            return true
        case let .settings(tab):
            return tab == nil
        case .account:
            return true
        }
    }

    public var sentinelURL: URL {
        var components = URLComponents()
        components.scheme = "sentinel"
        switch self {
        case let .live(cameraID):
            components.host = "live"
            if let cameraID {
                components.path = "/\(cameraID)"
            }
        case let .playback(cameraID, epochSeconds):
            components.host = "playback"
            if let cameraID {
                if let epochSeconds {
                    components.path = "/\(cameraID)/\(epochSeconds)"
                } else {
                    components.path = "/\(cameraID)"
                }
            }
        case .events:
            components.host = "events"
        case let .settings(tab):
            components.host = "settings"
            if let tab {
                components.path = "/\(tab.rawValue)"
            }
        case .account:
            components.host = "account"
        }
        // Components only contain validated ASCII route segments.
        return components.url ?? URL(string: "sentinel://live")!
    }

    public var hashPath: String {
        switch self {
        case let .live(cameraID):
            if let cameraID {
                return "#/live/\(cameraID)"
            }
            return "#/live"
        case let .playback(cameraID, epochSeconds):
            if let cameraID {
                if let epochSeconds {
                    return "#/playback/\(cameraID)/\(epochSeconds)"
                }
                return "#/playback/\(cameraID)"
            }
            return "#/playback"
        case .events:
            return "#/events"
        case let .settings(tab):
            if let tab {
                return "#/settings/\(tab.rawValue)"
            }
            return "#/settings"
        case .account:
            return "#/account"
        }
    }
}

/// Strict parser for `sentinel://` deep links and `#/` hash routes.
public enum DeepLinkParser {
    private static let maxInputLength = 256

    public static func parse(url: URL, knownCameraIDs: Set<String>? = nil) -> AppRoute? {
        parse(string: url.absoluteString, knownCameraIDs: knownCameraIDs)
    }

    public static func parse(string: String, knownCameraIDs: Set<String>? = nil) -> AppRoute? {
        guard !string.isEmpty, string.count <= maxInputLength else {
            return nil
        }

        // Reject ASCII control characters, backslashes, and encoded CRLF/slash tricks up front.
        for scalar in string.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\\" {
                return nil
            }
        }
        let lowerRaw = string.lowercased()
        if lowerRaw.contains("%0d") || lowerRaw.contains("%0a") || lowerRaw.contains("%5c") {
            return nil
        }

        let destination: String
        let segments: [String]

        if string.hasPrefix("#/") {
            // Reject protocol-relative open redirects such as `#//evil.example/live`.
            if string.hasPrefix("#//") {
                return nil
            }
            let remainder = String(string.dropFirst(2))
            if remainder.contains("?") || remainder.contains("#") {
                return nil
            }
            let rawParts = remainder.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard let first = rawParts.first, !first.isEmpty else {
                return nil
            }
            destination = first.lowercased()
            let rest = Array(rawParts.dropFirst())
            guard rest.allSatisfy({ isValidSegment($0) }) else {
                return nil
            }
            segments = rest
        } else if lowerRaw.hasPrefix("sentinel://") {
            guard let components = URLComponents(string: string),
                  let scheme = components.scheme?.lowercased(), scheme == "sentinel",
                  components.user == nil,
                  components.password == nil,
                  components.port == nil,
                  components.query == nil,
                  components.fragment == nil,
                  let host = components.host, !host.isEmpty
            else {
                return nil
            }
            destination = host.lowercased()
            let path = components.path
            if path.isEmpty || path == "/" {
                segments = []
            } else {
                let stripped = path.hasPrefix("/") ? String(path.dropFirst()) : path
                let rawParts = stripped.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard rawParts.allSatisfy({ isValidSegment($0) }) else {
                    return nil
                }
                segments = rawParts
            }
        } else {
            return nil
        }

        switch destination {
        case "live":
            guard segments.count <= 1 else { return nil }
            guard let cam = segments.first else {
                return .live(cameraID: nil)
            }
            if let known = knownCameraIDs, !known.contains(cam) {
                return .live(cameraID: nil)
            }
            return .live(cameraID: cam)

        case "playback":
            guard segments.count <= 2 else { return nil }
            guard let cam = segments.first else {
                return .playback(cameraID: nil, epochSeconds: nil)
            }
            if let known = knownCameraIDs, !known.contains(cam) {
                return .playback(cameraID: nil, epochSeconds: nil)
            }
            if segments.count == 2 {
                let epoch = parseNonNegativeInt(segments[1])
                return .playback(cameraID: cam, epochSeconds: epoch)
            }
            return .playback(cameraID: cam, epochSeconds: nil)

        case "events", "search":
            guard segments.isEmpty else { return nil }
            return .events

        case "settings":
            guard segments.count <= 1 else { return nil }
            guard let rawTab = segments.first else {
                return .settings(tab: nil)
            }
            return .settings(tab: SettingsTab.parse(rawTab))

        case "account":
            guard segments.isEmpty else { return nil }
            return .account

        default:
            return nil
        }
    }

    private static func isValidSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty, segment != ".", segment != ".." else {
            return false
        }
        return segment.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "-" || scalar == "_"
        }
    }

    private static func parseNonNegativeInt(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else {
            return nil
        }
        guard let value = Int(raw), value >= 0 else {
            return nil
        }
        return value
    }
}

/// Effective user role matching backend `viewer` / `operator` / `admin`.
public enum UserRole: String, Equatable, Hashable, Sendable {
    case viewer
    case operatorRole = "operator"
    case admin
}

/// How the current shell session was established.
public enum SessionKind: String, Equatable, Hashable, Sendable {
    case authOff
    case bypass
    case person
    case device
}

/// Normalized principal driving shell navigation, capabilities, and account menu.
public struct AppPrincipal: Equatable, Sendable {
    public let role: UserRole
    public let sessionKind: SessionKind
    public let displayName: String?
    public let hasTotp: Bool
    public let limited: Bool

    public init(
        role: UserRole,
        sessionKind: SessionKind,
        displayName: String? = nil,
        hasTotp: Bool = false,
        limited: Bool = false
    ) {
        self.role = role
        self.sessionKind = sessionKind
        self.displayName = displayName
        self.hasTotp = hasTotp
        self.limited = limited
    }

    public var isOperatorOrHigher: Bool {
        role == .operatorRole || role == .admin
    }

    public var isAdmin: Bool {
        role == .admin
    }

    public static func from(me: MeDTO) -> AppPrincipal {
        let sessionKind: SessionKind
        if !me.authEnabled {
            sessionKind = .authOff
        } else if me.via == "bypass" {
            sessionKind = .bypass
        } else if me.user?.kind == "device" {
            sessionKind = .device
        } else {
            sessionKind = .person
        }

        let role: UserRole
        if !me.authEnabled {
            role = .admin
        } else {
            switch (me.role ?? me.user?.role)?.lowercased() {
            case "admin": role = .admin
            case "operator": role = .operatorRole
            default: role = .viewer
            }
        }

        let rawName = me.user?.label ?? me.user?.username
        let trimmedName = rawName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (trimmedName?.isEmpty == false) ? trimmedName : nil

        return AppPrincipal(
            role: role,
            sessionKind: sessionKind,
            displayName: displayName,
            hasTotp: me.user?.hasTotp ?? false,
            limited: me.limited
        )
    }
}

/// Visibility state of a sidebar destination for a given principal and mode.
public enum DestinationState: Equatable, Sendable {
    case enabled
    case locked(tooltip: String, toastMessage: String)
    case hidden
}

/// Role-scoped shell capabilities (P-003..P-005, B-008).
public struct RoleCapabilities: Equatable, Sendable {
    public let showExportsButton: Bool
    public let showNotificationsBell: Bool
    public let canBookmark: Bool
    public let canOpenInPlayback: Bool
    public let canPersistLayout: Bool
    public let canDownloadModels: Bool
    public let canEditRecorderSettings: Bool
    public let visibleSettingsTabs: [SettingsTab]
    public let canAccessPlaybackMenu: Bool
    public let canAccessEventsMenu: Bool

    public init(
        showExportsButton: Bool,
        showNotificationsBell: Bool,
        canBookmark: Bool,
        canOpenInPlayback: Bool,
        canPersistLayout: Bool,
        canDownloadModels: Bool,
        canEditRecorderSettings: Bool,
        visibleSettingsTabs: [SettingsTab],
        canAccessPlaybackMenu: Bool,
        canAccessEventsMenu: Bool
    ) {
        self.showExportsButton = showExportsButton
        self.showNotificationsBell = showNotificationsBell
        self.canBookmark = canBookmark
        self.canOpenInPlayback = canOpenInPlayback
        self.canPersistLayout = canPersistLayout
        self.canDownloadModels = canDownloadModels
        self.canEditRecorderSettings = canEditRecorderSettings
        self.visibleSettingsTabs = visibleSettingsTabs
        self.canAccessPlaybackMenu = canAccessPlaybackMenu
        self.canAccessEventsMenu = canAccessEventsMenu
    }
}

/// Outcome of validating a target route against the active principal's role.
public enum RouteGuardResult: Equatable, Sendable {
    case allowed(AppRoute)
    case bounced(to: AppRoute, toastMessage: String)
}

/// Centralized role matrix for navigation, locked states, and route guarding.
public enum RoleMatrix {
    public static let viewerBounceToast =
        "Your account can watch live only; ask an admin for more access"

    public static func lockedToast(for destination: NavDestination) -> String {
        switch destination {
        case .playback:
            return "Playback needs an Operator or Admin account — ask an admin to change your role."
        case .events:
            return "Events needs an Operator or Admin account — ask an admin to change your role."
        case .live, .settings, .account:
            return "\(destination.rawValue.capitalized) needs an Operator or Admin account — ask an admin to change your role."
        }
    }

    public static func destinationState(
        _ destination: NavDestination,
        for principal: AppPrincipal,
        tvMode: Bool = false
    ) -> DestinationState {
        if principal.isOperatorOrHigher {
            return .enabled
        }
        switch destination {
        case .live, .settings, .account:
            return .enabled
        case .playback, .events:
            if tvMode {
                return .hidden
            }
            let message = lockedToast(for: destination)
            return .locked(tooltip: message, toastMessage: message)
        }
    }

    public static func capabilities(for principal: AppPrincipal) -> RoleCapabilities {
        let isOp = principal.isOperatorOrHigher
        let isAdmin = principal.isAdmin
        let tabs: [SettingsTab] = isAdmin
            ? [.recorder, .cameras, .display, .channelZero, .enhancement, .status, .security, .thisMac, .account]
            : [.thisDevice, .thisMac, .account]
        return RoleCapabilities(
            showExportsButton: isOp,
            showNotificationsBell: isOp,
            canBookmark: isOp,
            canOpenInPlayback: isOp,
            canPersistLayout: isOp,
            canDownloadModels: isAdmin,
            canEditRecorderSettings: isAdmin,
            visibleSettingsTabs: tabs,
            canAccessPlaybackMenu: isOp,
            canAccessEventsMenu: isOp
        )
    }

    public static func guardRoute(_ route: AppRoute, for principal: AppPrincipal) -> RouteGuardResult {
        switch route {
        case .playback, .events:
            if !principal.isOperatorOrHigher {
                return .bounced(to: .live(cameraID: nil), toastMessage: viewerBounceToast)
            }
            return .allowed(route)
        case let .settings(tab):
            if let tab, tab.isAdminOnly, !principal.isAdmin {
                return .allowed(.settings(tab: nil))
            }
            return .allowed(route)
        case .live, .account:
            return .allowed(route)
        }
    }
}

/// Actions emitted by the shell account menu.
public enum AccountMenuAction: Equatable, Sendable {
    case turnOnSignIn
    case signIn
    case openAccount
    case pairScreen
    case openUsersAndSecurity
    case signOut
    case signOutDevice
}

/// Single row inside the account menu.
public struct AccountMenuItem: Equatable, Sendable {
    public let title: String
    public let action: AccountMenuAction

    public init(title: String, action: AccountMenuAction) {
        self.title = title
        self.action = action
    }
}

/// Account menu content variant matching F-007 wording.
public struct AccountMenuContent: Equatable, Sendable {
    public let variant: SessionKind
    public let headerText: String?
    public let displayName: String?
    public let roleLabel: String?
    public let showTwoFactorBadge: Bool
    public let items: [AccountMenuItem]

    public init(
        variant: SessionKind,
        headerText: String?,
        displayName: String?,
        roleLabel: String?,
        showTwoFactorBadge: Bool,
        items: [AccountMenuItem]
    ) {
        self.variant = variant
        self.headerText = headerText
        self.displayName = displayName
        self.roleLabel = roleLabel
        self.showTwoFactorBadge = showTwoFactorBadge
        self.items = items
    }

    public static func build(for principal: AppPrincipal) -> AccountMenuContent {
        switch principal.sessionKind {
        case .authOff:
            return AccountMenuContent(
                variant: .authOff,
                headerText: "Sign-in is off — Anyone who can reach this address has full access.",
                displayName: nil,
                roleLabel: nil,
                showTwoFactorBadge: false,
                items: [
                    AccountMenuItem(title: "Turn on sign-in", action: .turnOnSignIn),
                ]
            )
        case .bypass:
            return AccountMenuContent(
                variant: .bypass,
                headerText: "Local network — Opened without signing in — this network is trusted.",
                displayName: nil,
                roleLabel: nil,
                showTwoFactorBadge: false,
                items: [
                    AccountMenuItem(title: "Sign in", action: .signIn),
                ]
            )
        case .device:
            let roleLabel: String
            switch principal.role {
            case .admin: roleLabel = "Admin"
            case .operatorRole: roleLabel = "Operator"
            case .viewer: roleLabel = "Viewer"
            }
            return AccountMenuContent(
                variant: .device,
                headerText: nil,
                displayName: principal.displayName ?? "This device",
                roleLabel: roleLabel,
                showTwoFactorBadge: false,
                items: [
                    AccountMenuItem(title: "Sign out this device", action: .signOutDevice),
                ]
            )
        case .person:
            let roleLabel: String
            switch principal.role {
            case .admin: roleLabel = "Admin"
            case .operatorRole: roleLabel = "Operator"
            case .viewer: roleLabel = "Viewer"
            }
            var items: [AccountMenuItem] = [
                AccountMenuItem(title: "Your account", action: .openAccount),
            ]
            if principal.isAdmin {
                items.append(AccountMenuItem(title: "Pair a TV or screen", action: .pairScreen))
                items.append(AccountMenuItem(title: "Users & security", action: .openUsersAndSecurity))
            }
            items.append(AccountMenuItem(title: "Sign out", action: .signOut))
            return AccountMenuContent(
                variant: .person,
                headerText: nil,
                displayName: principal.displayName,
                roleLabel: roleLabel,
                showTwoFactorBadge: principal.hasTotp,
                items: items
            )
        }
    }

    public static func build(for me: MeDTO) -> AccountMenuContent {
        build(for: AppPrincipal.from(me: me))
    }
}

/// User action that may lose unsaved changes.
public enum UnsavedChangesTrigger: Equatable, Sendable {
    case navigate(to: AppRoute)
    case switchSettingsTab(to: SettingsTab)
    case closeWindow
    case quitApp
}

/// Confirmation prompt presented when leaving a dirty form.
public struct UnsavedChangesPrompt: Equatable, Sendable {
    public let title: String
    public let trigger: UnsavedChangesTrigger

    public init(title: String = "Discard changes?", trigger: UnsavedChangesTrigger) {
        self.title = title
        self.trigger = trigger
    }
}

/// Decision returned by `UnsavedChangesGuard.request(_:)`.
public enum UnsavedChangesDecision: Equatable, Sendable {
    case proceed(UnsavedChangesTrigger)
    case prompt(UnsavedChangesPrompt)
}

/// Tracks dirty form state and any pending discard-confirmation prompt.
public struct UnsavedChangesGuard: Equatable, Sendable {
    public var isDirty: Bool
    public private(set) var pendingPrompt: UnsavedChangesPrompt?

    public init(isDirty: Bool = false) {
        self.isDirty = isDirty
        self.pendingPrompt = nil
    }

    public mutating func request(_ trigger: UnsavedChangesTrigger) -> UnsavedChangesDecision {
        guard isDirty else {
            return .proceed(trigger)
        }
        let prompt = UnsavedChangesPrompt(title: "Discard changes?", trigger: trigger)
        pendingPrompt = prompt
        return .prompt(prompt)
    }

    public mutating func resolveCancel() {
        pendingPrompt = nil
    }

    public mutating func resolveDiscard() -> UnsavedChangesTrigger? {
        guard let trigger = pendingPrompt?.trigger else {
            return nil
        }
        pendingPrompt = nil
        isDirty = false
        return trigger
    }
}

/// Result of attempting navigation through `RouterCore`.
public enum NavigationOutcome: Equatable, Sendable {
    case navigated(AppRoute)
    case bounced(to: AppRoute, toastMessage: String)
    case promptedDiscard(UnsavedChangesPrompt)
}

/// Pure, testable state machine coordinating routing, role guards, and unsaved changes.
public struct RouterCore: Equatable, Sendable {
    public private(set) var currentRoute: AppRoute
    public var principal: AppPrincipal
    public var tvMode: Bool
    public var unsavedGuard: UnsavedChangesGuard

    public init(
        initialRoute: AppRoute = .live(cameraID: nil),
        principal: AppPrincipal,
        tvMode: Bool = false,
        isDirty: Bool = false
    ) {
        self.currentRoute = initialRoute
        self.principal = principal
        self.tvMode = tvMode
        self.unsavedGuard = UnsavedChangesGuard(isDirty: isDirty)
    }

    public mutating func navigate(to route: AppRoute) -> NavigationOutcome {
        if route != currentRoute {
            switch unsavedGuard.request(.navigate(to: route)) {
            case .proceed:
                break
            case let .prompt(prompt):
                return .promptedDiscard(prompt)
            }
        }
        return applyGuardedRoute(route)
    }

    public mutating func openDeepLink(
        _ urlString: String,
        knownCameraIDs: Set<String>? = nil
    ) -> NavigationOutcome? {
        guard let route = DeepLinkParser.parse(string: urlString, knownCameraIDs: knownCameraIDs) else {
            return nil
        }
        return navigate(to: route)
    }

    public mutating func requestCloseWindow() -> UnsavedChangesDecision {
        unsavedGuard.request(.closeWindow)
    }

    public mutating func requestQuitApp() -> UnsavedChangesDecision {
        unsavedGuard.request(.quitApp)
    }

    public mutating func confirmDiscard() -> NavigationOutcome? {
        guard let trigger = unsavedGuard.resolveDiscard() else {
            return nil
        }
        switch trigger {
        case let .navigate(route):
            return applyGuardedRoute(route)
        case let .switchSettingsTab(tab):
            return applyGuardedRoute(.settings(tab: tab))
        case .closeWindow, .quitApp:
            return nil
        }
    }

    public mutating func cancelDiscard() {
        unsavedGuard.resolveCancel()
    }

    private mutating func applyGuardedRoute(_ route: AppRoute) -> NavigationOutcome {
        switch RoleMatrix.guardRoute(route, for: principal) {
        case let .allowed(allowed):
            currentRoute = allowed
            return .navigated(allowed)
        case let .bounced(target, toast):
            currentRoute = target
            return .bounced(to: target, toastMessage: toast)
        }
    }
}
