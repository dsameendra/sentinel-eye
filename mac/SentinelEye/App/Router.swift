// Observable main-actor router wrapping SentinelCore's pure RouterCore state machine.

import Foundation
import Observation
import SentinelCore

/// Main-actor observable navigation controller for the Sentinel Eye macOS shell.
@MainActor
@Observable
public final class Router {
    public private(set) var core: RouterCore
    public var toastMessage: String?
    /// What a click on the current toast does; nil for a plain message.
    public private(set) var toastAction: (@MainActor () -> Void)?
    public var pendingPrompt: UnsavedChangesPrompt?
    public var onAccountAction: ((AccountMenuAction) -> Void)?
    public var onConfirmCloseWindow: (() -> Void)?
    public var onConfirmQuitApp: (() -> Void)?

    public init(
        initialRoute: AppRoute = .live(cameraID: nil),
        principal: AppPrincipal = AppPrincipal(role: .viewer, sessionKind: .bypass),
        tvMode: Bool = false,
        isDirty: Bool = false
    ) {
        self.core = RouterCore(
            initialRoute: initialRoute,
            principal: principal,
            tvMode: tvMode,
            isDirty: isDirty
        )
    }

    public var currentRoute: AppRoute { core.currentRoute }
    public var currentDestination: NavDestination { core.currentRoute.destination }
    public var principal: AppPrincipal {
        get { core.principal }
        set { updatePrincipal(newValue) }
    }

    public func updatePrincipal(_ newPrincipal: AppPrincipal) {
        core.principal = newPrincipal
        if case let .bounced(target, toast) = RoleMatrix.guardRoute(core.currentRoute, for: newPrincipal) {
            let outcome = core.navigate(to: target)
            if case .promptedDiscard = outcome {
                showToast(toast)
            } else {
                apply(outcome)
                showToast(toast)
            }
        } else if case let .allowed(allowed) = RoleMatrix.guardRoute(core.currentRoute, for: newPrincipal),
                  allowed != core.currentRoute
        {
            _ = core.navigate(to: allowed)
        }
    }

    public var tvMode: Bool {
        get { core.tvMode }
        set { core.tvMode = newValue }
    }

    public var isDirty: Bool {
        get { core.unsavedGuard.isDirty }
        set { core.unsavedGuard.isDirty = newValue }
    }

    public var capabilities: RoleCapabilities {
        RoleMatrix.capabilities(for: core.principal)
    }

    public var accountMenu: AccountMenuContent {
        AccountMenuContent.build(for: core.principal)
    }

    public func destinationState(for destination: NavDestination) -> DestinationState {
        RoleMatrix.destinationState(destination, for: core.principal, tvMode: core.tvMode)
    }

    public func selectDestination(_ destination: NavDestination) {
        switch destinationState(for: destination) {
        case .enabled:
            let route: AppRoute
            switch destination {
            case .live: route = .live(cameraID: nil)
            case .playback: route = .playback(cameraID: nil, epochSeconds: nil)
            case .events: route = .events
            case .settings: route = .settings(tab: capabilities.visibleSettingsTabs.first)
            case .account: route = .account
            }
            navigate(to: route)
        case let .locked(_, toast):
            showToast(toast)
        case .hidden:
            break
        }
    }

    @discardableResult
    public func navigate(to route: AppRoute) -> NavigationOutcome {
        let outcome = core.navigate(to: route)
        apply(outcome)
        return outcome
    }

    @discardableResult
    public func openDeepLink(_ urlString: String, knownCameraIDs: Set<String>? = nil) -> NavigationOutcome? {
        guard let outcome = core.openDeepLink(urlString, knownCameraIDs: knownCameraIDs) else {
            return nil
        }
        apply(outcome)
        return outcome
    }

    @discardableResult
    public func openDeepLink(_ url: URL, knownCameraIDs: Set<String>? = nil) -> NavigationOutcome? {
        openDeepLink(url.absoluteString, knownCameraIDs: knownCameraIDs)
    }

    public func requestCloseWindow() -> UnsavedChangesDecision {
        let decision = core.requestCloseWindow()
        if case let .prompt(prompt) = decision {
            pendingPrompt = prompt
        }
        return decision
    }

    public func requestQuitApp() -> UnsavedChangesDecision {
        let decision = core.requestQuitApp()
        if case let .prompt(prompt) = decision {
            pendingPrompt = prompt
        }
        return decision
    }

    public func confirmDiscard() {
        let pendingTrigger = core.unsavedGuard.pendingPrompt?.trigger ?? pendingPrompt?.trigger
        let outcome = core.confirmDiscard()
        pendingPrompt = nil
        if let outcome {
            apply(outcome)
            return
        }
        switch pendingTrigger {
        case .closeWindow:
            onConfirmCloseWindow?()
        case .quitApp:
            onConfirmQuitApp?()
        case .navigate, .switchSettingsTab, .none:
            break
        }
    }

    public func cancelDiscard() {
        core.cancelDiscard()
        pendingPrompt = nil
    }

    public func handleAccountAction(_ action: AccountMenuAction) {
        switch action {
        case .openAccount:
            navigate(to: .account)
        case .openUsersAndSecurity:
            navigate(to: .settings(tab: .security))
        case .turnOnSignIn, .signIn, .pairScreen, .signOut, .signOutDevice:
            onAccountAction?(action)
        }
    }

    public func showToast(_ message: String, action: (@MainActor () -> Void)? = nil) {
        toastMessage = message
        toastAction = action
    }

    public func dismissToast() {
        toastMessage = nil
        toastAction = nil
    }

    private func apply(_ outcome: NavigationOutcome) {
        switch outcome {
        case .navigated:
            pendingPrompt = nil
        case let .bounced(_, toast):
            pendingPrompt = nil
            showToast(toast)
        case let .promptedDiscard(prompt):
            pendingPrompt = prompt
        }
    }
}
