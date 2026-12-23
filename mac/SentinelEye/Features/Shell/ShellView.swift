// Native macOS sidebar shell driven by Router, RoleMatrix, and DesignSystem tokens.

import SentinelCore
import SwiftUI

public struct ShellView: View {
    private let context: AppContext
    @Bindable private var router: Router
    @State private var isShowingAccountMenu = false
    @State private var isShowingExports = false

    public init(context: AppContext) {
        self.context = context
        router = context.router
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 224, max: 280)
        } detail: {
            ZStack(alignment: .bottom) {
                Color.sentinelGraphiteBg
                    .ignoresSafeArea()

                destinationView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let message = router.toastMessage {
                    toastOverlay(message)
                        .padding(DesignTokens.Spacing.lg)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: router.toastMessage)
        }
        .background(Color.sentinelGraphiteBg)
        .toolbar {
            // Exports is a panel, not a destination: it stays reachable from every screen, for operators and admins,
            // as long as the server lists any job.
            if router.capabilities.showExportsButton, let exports = context.features.exports,
               ExportTray.isButtonVisible(exports.jobs)
            {
                ToolbarItem {
                    exportsButton(inProgress: ExportTray.inProgressCount(exports.jobs))
                }
            }
            if router.capabilities.showNotificationsBell, let bell = context.features.bell {
                ToolbarItem {
                    BellButton(router: router, center: bell, offsetMinutes: context.features.recorderOffsetMinutes)
                }
            }
        }
        .confirmationDialog(
            router.pendingPrompt?.title ?? "Discard changes?",
            isPresented: Binding(
                get: { router.pendingPrompt != nil },
                set: { presented in
                    if !presented {
                        router.cancelDiscard()
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            Button("Discard", role: .destructive) {
                router.confirmDiscard()
            }
            Button("Cancel", role: .cancel) {
                router.cancelDiscard()
            }
        } message: {
            Text("You have unsaved changes. Leaving now will discard them.")
        }
    }

    private func exportsButton(inProgress: Int) -> some View {
        let title = inProgress > 0 ? "Exports — \(inProgress) in progress" : "Exports"
        return Button {
            isShowingExports.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "square.and.arrow.down.on.square")
                if inProgress > 0 {
                    Text(String(inProgress))
                        .font(.system(size: DesignTokens.Typography.micro, weight: .semibold))
                        .monospacedDigit()
                }
            }
        }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("shell.exports")
        .popover(isPresented: $isShowingExports, arrowEdge: .bottom) {
            ExportsScreen(context: context)
                .frame(width: 420, height: 360)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.sentinelAccentBlueText)
                Text("Sentinel Eye")
                    .font(.system(size: DesignTokens.Typography.body, weight: .semibold))
                    .foregroundStyle(Color.sentinelTextPrimary)
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.xs)

            List {
                ForEach(NavDestination.allCases, id: \.self) { destination in
                    sidebarRow(for: destination)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Spacer(minLength: 0)

            accountMenuButton
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.bottom, DesignTokens.Spacing.sm)
        }
        .background(Color.sentinelGraphitePanel)
    }

    @ViewBuilder
    private func sidebarRow(for destination: NavDestination) -> some View {
        let state = router.destinationState(for: destination)
        switch state {
        case .hidden:
            EmptyView()
        case .enabled:
            Button {
                router.selectDestination(destination)
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: symbolName(for: destination))
                        .frame(width: 18)
                    Text(label(for: destination))
                        .font(.system(size: DesignTokens.Typography.small, weight: .medium))
                    Spacer()
                }
                .foregroundStyle(
                    router.currentDestination == destination
                        ? Color.sentinelAccentBlueText
                        : Color.sentinelTextPrimary
                )
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(
                router.currentDestination == destination
                    ? Color.sentinelGraphitePanel2
                    : Color.clear
            )
            .accessibilityIdentifier("nav.\(destination.rawValue)")
        case let .locked(tooltip, _):
            Button {
                router.selectDestination(destination)
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: symbolName(for: destination))
                        .frame(width: 18)
                    Text(label(for: destination))
                        .font(.system(size: DesignTokens.Typography.small, weight: .medium))
                    Spacer()
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11))
                }
                .foregroundStyle(Color.sentinelTextMuted)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltip)
            .accessibilityIdentifier("nav.\(destination.rawValue).locked")
        }
    }

    private var accountMenuButton: some View {
        let menu = router.accountMenu
        return Button {
            isShowingAccountMenu.toggle()
        } label: {
            GlassSurface(name: "account-menu-trigger", cornerRadius: DesignTokens.Radius.sm) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: accountIcon(for: menu.variant))
                        .foregroundStyle(Color.sentinelAccentBlueText)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(menu.displayName ?? accountTitle(for: menu.variant))
                            .font(.system(size: DesignTokens.Typography.small, weight: .medium))
                            .foregroundStyle(Color.sentinelTextPrimary)
                            .lineLimit(1)
                        if let roleLabel = menu.roleLabel {
                            HStack(spacing: 4) {
                                Text(roleLabel)
                                    .font(.system(size: DesignTokens.Typography.micro))
                                    .foregroundStyle(Color.sentinelTextMuted)
                                if menu.showTwoFactorBadge {
                                    Text("2FA on")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(Color.sentinelArmedGreen)
                                }
                            }
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.sentinelTextMuted)
                }
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, DesignTokens.Spacing.xs + 2)
            }
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isShowingAccountMenu, arrowEdge: .trailing) {
            accountPopoverContent(menu)
        }
        .accessibilityIdentifier("shell.accountMenu")
    }

    private func accountPopoverContent(_ menu: AccountMenuContent) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            if let header = menu.headerText {
                Text(header)
                    .font(.system(size: DesignTokens.Typography.label))
                    .foregroundStyle(Color.sentinelTextMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
            } else if menu.displayName != nil || menu.roleLabel != nil {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    if let name = menu.displayName {
                        Text(name)
                            .font(.system(size: DesignTokens.Typography.small, weight: .semibold))
                            .foregroundStyle(Color.sentinelTextPrimary)
                    }
                    if menu.showTwoFactorBadge {
                        Text("2FA on")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.sentinelArmedGreen)
                    }
                }
                if let roleLabel = menu.roleLabel {
                    Text(roleLabel)
                        .font(.system(size: DesignTokens.Typography.micro))
                        .foregroundStyle(Color.sentinelTextMuted)
                }
                Divider()
            }

            ForEach(Array(menu.items.enumerated()), id: \.offset) { _, item in
                Button {
                    isShowingAccountMenu = false
                    router.handleAccountAction(item.action)
                } label: {
                    HStack {
                        Text(item.title)
                            .font(.system(size: DesignTokens.Typography.small))
                            .foregroundStyle(Color.sentinelTextPrimary)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("account.\(item.action)")
            }
        }
        .padding(DesignTokens.Spacing.md)
        .frame(width: 260)
        .background(Color.sentinelGraphitePanel)
    }

    @ViewBuilder
    private var destinationView: some View {
        switch router.currentDestination {
        case .live: LiveScreen(context: context)
        case .playback: PlaybackScreen(context: context)
        case .events: EventsScreen(context: context)
        case .settings: SettingsScreen(context: context)
        case .account: AccountScreen(context: context)
        }
    }

    private func toastOverlay(_ message: String) -> some View {
        GlassSurface(name: "toast", cornerRadius: DesignTokens.Radius.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if let action = router.toastAction {
                    Button {
                        router.dismissToast()
                        action()
                    } label: {
                        toastText(message)
                    }
                    .buttonStyle(.plain)
                } else {
                    toastText(message)
                }
                Button {
                    router.dismissToast()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.sentinelTextMuted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
        }
        .accessibilityIdentifier("shell.toast")
    }

    private func toastText(_ message: String) -> some View {
        Text(message)
            .font(.system(size: DesignTokens.Typography.small))
            .foregroundStyle(Color.sentinelTextPrimary)
    }

    private func symbolName(for destination: NavDestination) -> String {
        switch destination {
        case .live: return "video.fill"
        case .playback: return "clock.arrow.circlepath"
        case .events: return "bell.badge"
        case .settings: return "gearshape"
        case .account: return "person.circle"
        }
    }

    private func label(for destination: NavDestination) -> String {
        switch destination {
        case .live: return "Live"
        case .playback: return "Playback"
        case .events: return "Events"
        case .settings: return "Settings"
        case .account: return "Account"
        }
    }

    private func accountIcon(for variant: SessionKind) -> String {
        switch variant {
        case .authOff: return "lock.open"
        case .bypass: return "network"
        case .device: return "tv"
        case .person: return "person.circle.fill"
        }
    }

    private func accountTitle(for variant: SessionKind) -> String {
        switch variant {
        case .authOff: return "Sign-in is off"
        case .bypass: return "Local network"
        case .device: return "This device"
        case .person: return "Account"
        }
    }
}
