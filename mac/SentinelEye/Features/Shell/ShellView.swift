// Native macOS sidebar shell driven by Router, RoleMatrix, and DesignSystem tokens.

import SentinelCore
import SwiftUI

public struct ShellView: View {
    @Bindable private var router: Router
    @State private var isShowingAccountMenu = false

    public init(router: Router) {
        self.router = router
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
            }
        }
        .padding(DesignTokens.Spacing.md)
        .frame(width: 260)
        .background(Color.sentinelGraphitePanel)
    }

    @ViewBuilder
    private var destinationView: some View {
        switch router.currentRoute {
        case let .live(cameraID):
            placeholderPane(
                title: "Live",
                subtitle: cameraID.map { "Camera \($0)" } ?? "Live grid ready",
                symbol: "video.fill"
            )
        case let .playback(cameraID, epochSeconds):
            let detail: String = {
                if let cameraID, let epochSeconds {
                    return "Camera \(cameraID) @ \(epochSeconds)"
                }
                if let cameraID {
                    return "Camera \(cameraID)"
                }
                return "Multi-camera playback ready"
            }()
            placeholderPane(title: "Playback", subtitle: detail, symbol: "clock.arrow.circlepath")
        case .events:
            placeholderPane(title: "Events", subtitle: "Event search & bookmarks ready", symbol: "bell.badge")
        case let .settings(tab):
            placeholderPane(
                title: "Settings",
                subtitle: tab.map { "Tab: \($0.rawValue)" } ?? "Settings ready",
                symbol: "gearshape"
            )
        case .account:
            placeholderPane(title: "Account", subtitle: "Account preferences ready", symbol: "person.circle")
        }
    }

    private func placeholderPane(title: String, subtitle: String, symbol: String) -> some View {
        GlassSurface(name: "pane-\(title.lowercased())", cornerRadius: DesignTokens.Radius.lg) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: symbol)
                    .font(.system(size: 32, weight: .regular))
                    .foregroundStyle(Color.sentinelAccentBlueText)
                Text(title)
                    .font(.system(size: DesignTokens.Typography.title, weight: .semibold))
                    .foregroundStyle(Color.sentinelTextPrimary)
                Text(subtitle)
                    .font(.system(size: DesignTokens.Typography.body))
                    .foregroundStyle(Color.sentinelTextMuted)
            }
            .padding(DesignTokens.Spacing.xl)
        }
        .accessibilityIdentifier("pane.\(title.lowercased())")
    }

    private func toastOverlay(_ message: String) -> some View {
        GlassSurface(name: "toast", cornerRadius: DesignTokens.Radius.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(message)
                    .font(.system(size: DesignTokens.Typography.small))
                    .foregroundStyle(Color.sentinelTextPrimary)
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
