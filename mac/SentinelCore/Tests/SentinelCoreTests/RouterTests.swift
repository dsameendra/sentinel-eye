// U-29 / AC-212..AC-215 / F-001..F-007 / P-003..P-005 / P-013 / B-008:
// Fail-first tests for typed AppRoute, deep-link parsing/formatting, role matrix,
// locked destinations, account menu variants, and unsaved-changes guard.
//
// Exact public Swift API contract expected in SentinelCore
// (mac/SentinelCore/Sources/SentinelCore/App/RouterCore.swift):
//
//   public enum NavDestination: String, CaseIterable, Equatable, Hashable, Sendable {
//       case live
//       case playback
//       case events
//       case settings
//       case account
//   }
//
//   public enum SettingsTab: String, CaseIterable, Equatable, Hashable, Sendable {
//       case recorder
//       case cameras
//       case display
//       case channelZero = "channel-zero"
//       case enhancement
//       case status
//       case security
//       case thisMac = "this-mac"
//       case thisDevice = "this-device"
//       case account
//       public var isAdminOnly: Bool { get }
//       public static func parse(_ raw: String) -> SettingsTab?
//   }
//
//   public enum AppRoute: Equatable, Hashable, Sendable {
//       case live(cameraID: String?)
//       case playback(cameraID: String?, epochSeconds: Int?)
//       case events
//       case settings(tab: SettingsTab?)
//       case account
//       public var destination: NavDestination { get }
//       public var sentinelURL: URL { get }
//       public var hashPath: String { get }
//       public var isRoot: Bool { get }
//   }
//
//   public enum DeepLinkParser {
//       public static func parse(url: URL, knownCameraIDs: Set<String>? = nil) -> AppRoute?
//       public static func parse(string: String, knownCameraIDs: Set<String>? = nil) -> AppRoute?
//   }
//
//   public enum UserRole: String, Equatable, Hashable, Sendable {
//       case viewer
//       case operatorRole = "operator"
//       case admin
//   }
//
//   public enum SessionKind: String, Equatable, Hashable, Sendable {
//       case authOff
//       case bypass
//       case person
//       case device
//   }
//
//   public struct AppPrincipal: Equatable, Sendable {
//       public let role: UserRole
//       public let sessionKind: SessionKind
//       public let displayName: String?
//       public let hasTotp: Bool
//       public let limited: Bool
//       public init(
//           role: UserRole,
//           sessionKind: SessionKind,
//           displayName: String? = nil,
//           hasTotp: Bool = false,
//           limited: Bool = false
//       )
//       public var isOperatorOrHigher: Bool { get }
//       public var isAdmin: Bool { get }
//       public static func from(me: MeDTO) -> AppPrincipal
//   }
//
//   public enum DestinationState: Equatable, Sendable {
//       case enabled
//       case locked(tooltip: String, toastMessage: String)
//       case hidden
//   }
//
//   public struct RoleCapabilities: Equatable, Sendable {
//       public let showExportsButton: Bool
//       public let showNotificationsBell: Bool
//       public let canBookmark: Bool
//       public let canOpenInPlayback: Bool
//       public let canPersistLayout: Bool
//       public let canDownloadModels: Bool
//       public let canEditRecorderSettings: Bool
//       public let visibleSettingsTabs: [SettingsTab]
//       public let canAccessPlaybackMenu: Bool
//       public let canAccessEventsMenu: Bool
//   }
//
//   public enum RouteGuardResult: Equatable, Sendable {
//       case allowed(AppRoute)
//       case bounced(to: AppRoute, toastMessage: String)
//   }
//
//   public enum RoleMatrix {
//       public static let viewerBounceToast: String
//           // "Your account can watch live only; ask an admin for more access"
//       public static func lockedToast(for destination: NavDestination) -> String
//           // "Playback needs an Operator or Admin account — ask an admin to change your role."
//           // "Events needs an Operator or Admin account — ask an admin to change your role."
//       public static func destinationState(
//           _ destination: NavDestination,
//           for principal: AppPrincipal,
//           tvMode: Bool = false
//       ) -> DestinationState
//       public static func capabilities(for principal: AppPrincipal) -> RoleCapabilities
//       public static func guardRoute(_ route: AppRoute, for principal: AppPrincipal) -> RouteGuardResult
//   }
//
//   public enum AccountMenuAction: Equatable, Sendable {
//       case turnOnSignIn
//       case signIn
//       case openAccount
//       case pairScreen
//       case openUsersAndSecurity
//       case signOut
//       case signOutDevice
//   }
//
//   public struct AccountMenuItem: Equatable, Sendable {
//       public let title: String
//       public let action: AccountMenuAction
//       public init(title: String, action: AccountMenuAction)
//   }
//
//   public struct AccountMenuContent: Equatable, Sendable {
//       public let variant: SessionKind
//       public let headerText: String?
//       public let displayName: String?
//       public let roleLabel: String?
//       public let showTwoFactorBadge: Bool
//       public let items: [AccountMenuItem]
//       public static func build(for principal: AppPrincipal) -> AccountMenuContent
//       public static func build(for me: MeDTO) -> AccountMenuContent
//   }
//
//   public enum UnsavedChangesTrigger: Equatable, Sendable {
//       case navigate(to: AppRoute)
//       case switchSettingsTab(to: SettingsTab)
//       case closeWindow
//       case quitApp
//   }
//
//   public struct UnsavedChangesPrompt: Equatable, Sendable {
//       public let title: String // "Discard changes?"
//       public let trigger: UnsavedChangesTrigger
//       public init(title: String = "Discard changes?", trigger: UnsavedChangesTrigger)
//   }
//
//   public enum UnsavedChangesDecision: Equatable, Sendable {
//       case proceed(UnsavedChangesTrigger)
//       case prompt(UnsavedChangesPrompt)
//   }
//
//   public struct UnsavedChangesGuard: Equatable, Sendable {
//       public var isDirty: Bool
//       public private(set) var pendingPrompt: UnsavedChangesPrompt?
//       public init(isDirty: Bool = false)
//       public mutating func request(_ trigger: UnsavedChangesTrigger) -> UnsavedChangesDecision
//       public mutating func resolveCancel()
//       public mutating func resolveDiscard() -> UnsavedChangesTrigger?
//   }
//
//   public enum NavigationOutcome: Equatable, Sendable {
//       case navigated(AppRoute)
//       case bounced(to: AppRoute, toastMessage: String)
//       case promptedDiscard(UnsavedChangesPrompt)
//   }
//
//   public struct RouterCore: Equatable, Sendable {
//       public private(set) var currentRoute: AppRoute
//       public var principal: AppPrincipal
//       public var tvMode: Bool
//       public var unsavedGuard: UnsavedChangesGuard
//       public init(
//           initialRoute: AppRoute = .live(cameraID: nil),
//           principal: AppPrincipal,
//           tvMode: Bool = false,
//           isDirty: Bool = false
//       )
//       public mutating func navigate(to route: AppRoute) -> NavigationOutcome
//       public mutating func openDeepLink(
//           _ urlString: String,
//           knownCameraIDs: Set<String>? = nil
//       ) -> NavigationOutcome?
//       public mutating func requestCloseWindow() -> UnsavedChangesDecision
//       public mutating func requestQuitApp() -> UnsavedChangesDecision
//       public mutating func confirmDiscard() -> NavigationOutcome?
//       public mutating func cancelDiscard()
//   }

import Foundation
import Testing

@testable import SentinelCore

// MARK: - Stub MeDTO Helpers (matching tools/mac_stub_backend.py scenarios)

private let meAuthOff = MeDTO(
    authEnabled: false,
    via: "none",
    role: "admin",
    limited: false,
    sessionId: nil,
    user: nil
)

private let meViewer = MeDTO(
    authEnabled: true,
    via: "session",
    role: "viewer",
    limited: false,
    sessionId: "sess-viewer",
    user: MeUserDTO(id: 2, username: "alice", kind: "person", label: "Alice", role: "viewer", hasTotp: false)
)

private let meOperator = MeDTO(
    authEnabled: true,
    via: "session",
    role: "operator",
    limited: false,
    sessionId: "sess-op",
    user: MeUserDTO(id: 3, username: "bob", kind: "person", label: "Bob", role: "operator", hasTotp: true)
)

private let meAdmin = MeDTO(
    authEnabled: true,
    via: "session",
    role: "admin",
    limited: false,
    sessionId: "sess-admin",
    user: MeUserDTO(id: 1, username: "root", kind: "person", label: "Admin User", role: "admin", hasTotp: true)
)

private let meDeviceViewer = MeDTO(
    authEnabled: true,
    via: "session",
    role: "viewer",
    limited: false,
    sessionId: "sess-tv",
    user: MeUserDTO(id: 10, username: "lobby-tv", kind: "device", label: "Lobby TV", role: "viewer", hasTotp: false)
)

private let meDeviceViewerUnnamed = MeDTO(
    authEnabled: true,
    via: "session",
    role: "viewer",
    limited: false,
    sessionId: "sess-tv-2",
    user: MeUserDTO(id: 11, username: nil, kind: "device", label: nil, role: "viewer", hasTotp: false)
)

private let meBypassViewer = MeDTO(
    authEnabled: true,
    via: "bypass",
    role: "viewer",
    limited: false,
    sessionId: nil,
    user: nil
)

// MARK: - 1. Deep-Link Parsing & Formatting (AC-214, F-004)

@Suite("Router Deep Links")
struct RouterDeepLinkTests {
    @Test("Round-trips all typed AppRoute values through sentinel:// URLs and hash paths")
    func roundTripsAllRoutes() {
        let routes: [AppRoute] = [
            .live(cameraID: nil),
            .live(cameraID: "cam1"),
            .playback(cameraID: nil, epochSeconds: nil),
            .playback(cameraID: "c2", epochSeconds: nil),
            .playback(cameraID: "c2", epochSeconds: 1_700_000_000),
            .events,
            .settings(tab: nil),
            .settings(tab: .recorder),
            .settings(tab: .channelZero),
            .settings(tab: .thisMac),
            .settings(tab: .thisDevice),
            .settings(tab: .account),
            .account,
        ]

        for route in routes {
            let url = route.sentinelURL
            #expect(url.scheme == "sentinel")
            #expect(DeepLinkParser.parse(url: url) == route)
            #expect(DeepLinkParser.parse(string: url.absoluteString) == route)

            let hash = route.hashPath
            #expect(hash.hasPrefix("#/"))
            #expect(DeepLinkParser.parse(string: hash) == route)
        }
    }

    @Test("Parses #/search and sentinel://search as events alias")
    func parsesSearchAliasAsEvents() {
        #expect(DeepLinkParser.parse(string: "#/search") == .events)
        #expect(DeepLinkParser.parse(string: "sentinel://search") == .events)
        #expect(DeepLinkParser.parse(string: "SENTINEL://SEARCH") == .events)
    }

    @Test("Falls back to destination root for unknown camera IDs and unknown settings tabs")
    func fallsBackForUnknownIDsAndTabs() {
        let known: Set<String> = ["cam1", "cam2"]

        #expect(DeepLinkParser.parse(string: "sentinel://live/unknown", knownCameraIDs: known) == .live(cameraID: nil))
        #expect(DeepLinkParser.parse(string: "sentinel://live/cam1", knownCameraIDs: known) == .live(cameraID: "cam1"))
        #expect(
            DeepLinkParser.parse(string: "sentinel://playback/unknown/1700000000", knownCameraIDs: known)
                == .playback(cameraID: nil, epochSeconds: nil)
        )
        #expect(
            DeepLinkParser.parse(string: "sentinel://playback/cam2/1700000000", knownCameraIDs: known)
                == .playback(cameraID: "cam2", epochSeconds: 1_700_000_000)
        )
        #expect(DeepLinkParser.parse(string: "sentinel://settings/nonexistent") == .settings(tab: nil))
        #expect(DeepLinkParser.parse(string: "#/settings/bogus-tab") == .settings(tab: nil))
    }

    @Test("Drops invalid or negative epochSeconds on playback links without crashing")
    func dropsInvalidEpochSeconds() {
        #expect(DeepLinkParser.parse(string: "sentinel://playback/cam1/notanumber") == .playback(cameraID: "cam1", epochSeconds: nil))
        #expect(DeepLinkParser.parse(string: "sentinel://playback/cam1/-42") == .playback(cameraID: "cam1", epochSeconds: nil))
        #expect(DeepLinkParser.parse(string: "sentinel://playback/cam1/0") == .playback(cameraID: "cam1", epochSeconds: 0))
    }

    @Test("Rejects external schemes, open redirects, invalid characters, and unknown routes")
    func rejectsUnsafeAndInvalidLinks() {
        let rejected = [
            "",
            "http://example.com/live",
            "https://example.com/live/cam1",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "//evil.example/live",
            "#//evil.example/live",
            "sentinel://user:pass@live/cam1",
            "sentinel://live:8007/cam1",
            "sentinel://live/cam1\\evil",
            "sentinel://live/..",
            "sentinel://live/cam1\nX-Injected: 1",
            "sentinel://live/cam1%0d%0a",
            "sentinel://live/cam 1",
            "sentinel://unknown-destination",
            "#/login",
            "#/signin",
            "sentinel://logout",
            "sentinel://live/" + String(repeating: "a", count: 300),
        ]

        for raw in rejected {
            #expect(DeepLinkParser.parse(string: raw) == nil, "Expected rejection for: \(raw)")
        }
    }

    @Test("isRoot reflects whether route has no camera/tab parameters")
    func isRootHelper() {
        #expect(AppRoute.live(cameraID: nil).isRoot == true)
        #expect(AppRoute.live(cameraID: "cam1").isRoot == false)
        #expect(AppRoute.playback(cameraID: nil, epochSeconds: nil).isRoot == true)
        #expect(AppRoute.playback(cameraID: "cam1", epochSeconds: nil).isRoot == false)
        #expect(AppRoute.events.isRoot == true)
        #expect(AppRoute.settings(tab: nil).isRoot == true)
        #expect(AppRoute.settings(tab: .status).isRoot == false)
        #expect(AppRoute.account.isRoot == true)
    }
}

// MARK: - 2. Role Matrix & Locked Destinations (AC-213, F-001..F-003, P-003..P-005, P-013, B-008)

@Suite("Router Role Matrix")
struct RouterRoleMatrixTests {
    @Test("Maps all five stub scenarios plus auth-off to AppPrincipal")
    func mapsMeDTOToPrincipal() {
        let authOff = AppPrincipal.from(me: meAuthOff)
        #expect(authOff.sessionKind == .authOff)
        #expect(authOff.role == .admin)
        #expect(authOff.isAdmin == true)
        #expect(authOff.isOperatorOrHigher == true)

        let viewer = AppPrincipal.from(me: meViewer)
        #expect(viewer.sessionKind == .person)
        #expect(viewer.role == .viewer)
        #expect(viewer.isOperatorOrHigher == false)
        #expect(viewer.isAdmin == false)

        let op = AppPrincipal.from(me: meOperator)
        #expect(op.sessionKind == .person)
        #expect(op.role == .operatorRole)
        #expect(op.isOperatorOrHigher == true)
        #expect(op.isAdmin == false)

        let admin = AppPrincipal.from(me: meAdmin)
        #expect(admin.sessionKind == .person)
        #expect(admin.role == .admin)
        #expect(admin.isOperatorOrHigher == true)
        #expect(admin.isAdmin == true)

        let device = AppPrincipal.from(me: meDeviceViewer)
        #expect(device.sessionKind == .device)
        #expect(device.role == .viewer)
        #expect(device.isOperatorOrHigher == false)

        let bypass = AppPrincipal.from(me: meBypassViewer)
        #expect(bypass.sessionKind == .bypass)
        #expect(bypass.role == .viewer)
        #expect(bypass.isOperatorOrHigher == false)
    }

    @Test("Viewers see Playback and Events locked (never hidden) with F-002 wording; hidden only in TV mode")
    func viewerDestinationsLockedOrHiddenInTVMode() {
        let viewers = [
            AppPrincipal.from(me: meViewer),
            AppPrincipal.from(me: meDeviceViewer),
            AppPrincipal.from(me: meBypassViewer),
        ]

        let expectedPlaybackToast =
            "Playback needs an Operator or Admin account — ask an admin to change your role."
        let expectedEventsToast =
            "Events needs an Operator or Admin account — ask an admin to change your role."

        for principal in viewers {
            #expect(RoleMatrix.destinationState(.live, for: principal) == .enabled)
            #expect(RoleMatrix.destinationState(.settings, for: principal) == .enabled)
            #expect(RoleMatrix.destinationState(.account, for: principal) == .enabled)

            if case let .locked(tooltip, toast) = RoleMatrix.destinationState(.playback, for: principal) {
                #expect(toast == expectedPlaybackToast)
                #expect(!tooltip.isEmpty)
            } else {
                Issue.record("Expected playback to be locked for \(principal)")
            }

            if case let .locked(tooltip, toast) = RoleMatrix.destinationState(.events, for: principal) {
                #expect(toast == expectedEventsToast)
                #expect(!tooltip.isEmpty)
            } else {
                Issue.record("Expected events to be locked for \(principal)")
            }

            // TV mode hides locked destinations (F-001)
            #expect(RoleMatrix.destinationState(.playback, for: principal, tvMode: true) == .hidden)
            #expect(RoleMatrix.destinationState(.events, for: principal, tvMode: true) == .hidden)
            #expect(RoleMatrix.destinationState(.live, for: principal, tvMode: true) == .enabled)
        }
    }

    @Test("Operator, Admin, and Auth-Off have all destinations enabled")
    func elevatedRolesHaveAllDestinationsEnabled() {
        let elevated = [
            AppPrincipal.from(me: meOperator),
            AppPrincipal.from(me: meAdmin),
            AppPrincipal.from(me: meAuthOff),
        ]
        for principal in elevated {
            for dest in NavDestination.allCases {
                #expect(RoleMatrix.destinationState(dest, for: principal) == .enabled)
                #expect(RoleMatrix.destinationState(dest, for: principal, tvMode: true) == .enabled)
            }
        }
    }

    @Test("Capabilities matrix matches P-003, P-004, P-005, and B-008")
    func capabilitiesMatrix() {
        let viewerCaps = RoleMatrix.capabilities(for: AppPrincipal.from(me: meViewer))
        #expect(viewerCaps.showExportsButton == false)
        #expect(viewerCaps.showNotificationsBell == false)
        #expect(viewerCaps.canBookmark == false)
        #expect(viewerCaps.canOpenInPlayback == false)
        #expect(viewerCaps.canPersistLayout == false)
        #expect(viewerCaps.canDownloadModels == false)
        #expect(viewerCaps.canEditRecorderSettings == false)
        #expect(viewerCaps.canAccessPlaybackMenu == false)
        #expect(viewerCaps.canAccessEventsMenu == false)
        #expect(viewerCaps.visibleSettingsTabs == [.thisDevice, .thisMac, .account])

        let opCaps = RoleMatrix.capabilities(for: AppPrincipal.from(me: meOperator))
        #expect(opCaps.showExportsButton == true)
        #expect(opCaps.showNotificationsBell == true)
        #expect(opCaps.canBookmark == true)
        #expect(opCaps.canOpenInPlayback == true)
        #expect(opCaps.canPersistLayout == true)
        #expect(opCaps.canDownloadModels == false)
        #expect(opCaps.canEditRecorderSettings == false)
        #expect(opCaps.canAccessPlaybackMenu == true)
        #expect(opCaps.canAccessEventsMenu == true)
        #expect(opCaps.visibleSettingsTabs == [.thisDevice, .thisMac, .account])

        let adminCaps = RoleMatrix.capabilities(for: AppPrincipal.from(me: meAdmin))
        #expect(adminCaps.showExportsButton == true)
        #expect(adminCaps.showNotificationsBell == true)
        #expect(adminCaps.canBookmark == true)
        #expect(adminCaps.canOpenInPlayback == true)
        #expect(adminCaps.canPersistLayout == true)
        #expect(adminCaps.canDownloadModels == true)
        #expect(adminCaps.canEditRecorderSettings == true)
        #expect(adminCaps.canAccessPlaybackMenu == true)
        #expect(adminCaps.canAccessEventsMenu == true)
        #expect(adminCaps.visibleSettingsTabs == [
            .recorder, .cameras, .display, .channelZero, .enhancement, .status, .security, .thisMac, .account,
        ])
    }

    @Test("Route guard bounces viewers from Playback/Events to Live with F-003 wording")
    func routeGuardBouncesViewers() {
        let expectedBounce = "Your account can watch live only; ask an admin for more access"
        let viewer = AppPrincipal.from(me: meViewer)

        #expect(
            RoleMatrix.guardRoute(.playback(cameraID: "cam1", epochSeconds: 100), for: viewer)
                == .bounced(to: .live(cameraID: nil), toastMessage: expectedBounce)
        )
        #expect(
            RoleMatrix.guardRoute(.events, for: viewer)
                == .bounced(to: .live(cameraID: nil), toastMessage: expectedBounce)
        )
        #expect(RoleMatrix.guardRoute(.live(cameraID: "cam1"), for: viewer) == .allowed(.live(cameraID: "cam1")))
        #expect(RoleMatrix.guardRoute(.settings(tab: .recorder), for: viewer) == .allowed(.settings(tab: nil)))
        #expect(RoleMatrix.guardRoute(.settings(tab: .thisDevice), for: viewer) == .allowed(.settings(tab: .thisDevice)))
        #expect(RoleMatrix.guardRoute(.account, for: viewer) == .allowed(.account))

        let op = AppPrincipal.from(me: meOperator)
        #expect(
            RoleMatrix.guardRoute(.playback(cameraID: "cam1", epochSeconds: 100), for: op)
                == .allowed(.playback(cameraID: "cam1", epochSeconds: 100))
        )
        #expect(RoleMatrix.guardRoute(.events, for: op) == .allowed(.events))
        #expect(RoleMatrix.guardRoute(.settings(tab: .security), for: op) == .allowed(.settings(tab: nil)))

        let admin = AppPrincipal.from(me: meAdmin)
        #expect(RoleMatrix.guardRoute(.settings(tab: .security), for: admin) == .allowed(.settings(tab: .security)))
    }
}

// MARK: - 3. Account Menu Variants (AC-212, F-007)

@Suite("Account Menu Variants")
struct AccountMenuVariantTests {
    @Test("Auth-off variant matches F-007 wording and Turn on sign-in item")
    func authOffMenu() {
        let menu = AccountMenuContent.build(for: meAuthOff)
        #expect(menu.variant == .authOff)
        #expect(menu.headerText == "Sign-in is off — Anyone who can reach this address has full access.")
        #expect(menu.items == [AccountMenuItem(title: "Turn on sign-in", action: .turnOnSignIn)])
    }

    @Test("Trusted-network bypass variant matches F-007 wording and Sign in item")
    func bypassMenu() {
        let menu = AccountMenuContent.build(for: meBypassViewer)
        #expect(menu.variant == .bypass)
        #expect(menu.headerText == "Local network — Opened without signing in — this network is trusted.")
        #expect(menu.items == [AccountMenuItem(title: "Sign in", action: .signIn)])
    }

    @Test("Person viewer/operator menu omits admin items and shows 2FA badge when enabled")
    func personNonAdminMenu() {
        let viewerMenu = AccountMenuContent.build(for: meViewer)
        #expect(viewerMenu.variant == .person)
        #expect(viewerMenu.displayName == "Alice")
        #expect(viewerMenu.showTwoFactorBadge == false)
        #expect(viewerMenu.items == [
            AccountMenuItem(title: "Your account", action: .openAccount),
            AccountMenuItem(title: "Sign out", action: .signOut),
        ])

        let opMenu = AccountMenuContent.build(for: meOperator)
        #expect(opMenu.variant == .person)
        #expect(opMenu.displayName == "Bob")
        #expect(opMenu.showTwoFactorBadge == true)
        #expect(opMenu.items == [
            AccountMenuItem(title: "Your account", action: .openAccount),
            AccountMenuItem(title: "Sign out", action: .signOut),
        ])
    }

    @Test("Person admin menu includes Pair a TV or screen and Users & security")
    func personAdminMenu() {
        let adminMenu = AccountMenuContent.build(for: meAdmin)
        #expect(adminMenu.variant == .person)
        #expect(adminMenu.displayName == "Admin User")
        #expect(adminMenu.showTwoFactorBadge == true)
        #expect(adminMenu.items == [
            AccountMenuItem(title: "Your account", action: .openAccount),
            AccountMenuItem(title: "Pair a TV or screen", action: .pairScreen),
            AccountMenuItem(title: "Users & security", action: .openUsersAndSecurity),
            AccountMenuItem(title: "Sign out", action: .signOut),
        ])
    }

    @Test("Device session menu shows name or This device and Sign out this device only")
    func deviceMenu() {
        let named = AccountMenuContent.build(for: meDeviceViewer)
        #expect(named.variant == .device)
        #expect(named.displayName == "Lobby TV")
        #expect(named.items == [AccountMenuItem(title: "Sign out this device", action: .signOutDevice)])

        let unnamed = AccountMenuContent.build(for: meDeviceViewerUnnamed)
        #expect(unnamed.variant == .device)
        #expect(unnamed.displayName == "This device")
        #expect(unnamed.items == [AccountMenuItem(title: "Sign out this device", action: .signOutDevice)])
    }
}

// MARK: - 4. Unsaved-Changes Guard & RouterCore (AC-215, F-005)

@Suite("Unsaved Changes Guard & RouterCore")
struct UnsavedChangesGuardTests {
    @Test("Clean guard proceeds immediately with no prompt")
    func cleanGuardProceeds() {
        var guardState = UnsavedChangesGuard(isDirty: false)
        #expect(guardState.request(.closeWindow) == .proceed(.closeWindow))
        #expect(guardState.request(.quitApp) == .proceed(.quitApp))
        #expect(guardState.request(.switchSettingsTab(to: .cameras)) == .proceed(.switchSettingsTab(to: .cameras)))
        #expect(guardState.pendingPrompt == nil)
    }

    @Test("Dirty guard prompts Discard changes?, Cancel preserves dirty state, Discard clears and returns trigger")
    func dirtyGuardTransitions() {
        var guardState = UnsavedChangesGuard(isDirty: true)

        let decision = guardState.request(.switchSettingsTab(to: .display))
        let expectedPrompt = UnsavedChangesPrompt(title: "Discard changes?", trigger: .switchSettingsTab(to: .display))
        #expect(decision == .prompt(expectedPrompt))
        #expect(guardState.pendingPrompt == expectedPrompt)

        // Cancel keeps dirty state and clears prompt
        guardState.resolveCancel()
        #expect(guardState.pendingPrompt == nil)
        #expect(guardState.isDirty == true)

        // Re-request close window and discard
        let closeDecision = guardState.request(.closeWindow)
        #expect(closeDecision == .prompt(UnsavedChangesPrompt(title: "Discard changes?", trigger: .closeWindow)))
        let resumed = guardState.resolveDiscard()
        #expect(resumed == .closeWindow)
        #expect(guardState.isDirty == false)
        #expect(guardState.pendingPrompt == nil)
    }

    @Test("RouterCore coordinates navigation, discard prompt, cancel, and confirm")
    func routerCoreFlow() {
        var router = RouterCore(
            initialRoute: .settings(tab: .recorder),
            principal: AppPrincipal.from(me: meAdmin),
            isDirty: true
        )

        let promptOutcome = router.navigate(to: .events)
        #expect(promptOutcome == .promptedDiscard(UnsavedChangesPrompt(title: "Discard changes?", trigger: .navigate(to: .events))))
        #expect(router.currentRoute == .settings(tab: .recorder))

        router.cancelDiscard()
        #expect(router.currentRoute == .settings(tab: .recorder))
        #expect(router.unsavedGuard.isDirty == true)

        _ = router.navigate(to: .events)
        let confirmed = router.confirmDiscard()
        #expect(confirmed == .navigated(.events))
        #expect(router.currentRoute == .events)
        #expect(router.unsavedGuard.isDirty == false)
    }

    @Test("RouterCore deep-link bounce for viewer updates route to Live with bounce toast")
    func routerCoreViewerDeepLinkBounce() {
        var router = RouterCore(
            initialRoute: .live(cameraID: nil),
            principal: AppPrincipal.from(me: meViewer)
        )
        let outcome = router.openDeepLink("sentinel://playback/cam1/1700000000", knownCameraIDs: ["cam1"])
        #expect(
            outcome == .bounced(
                to: .live(cameraID: nil),
                toastMessage: "Your account can watch live only; ask an admin for more access"
            )
        )
        #expect(router.currentRoute == .live(cameraID: nil))
        #expect(router.openDeepLink("http://evil.example/events") == nil)
    }
}
