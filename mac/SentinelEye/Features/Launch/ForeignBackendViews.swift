import SentinelCore
import SwiftUI

/// Blocking launch sheet shown when another Sentinel Eye backend or go2rtc API
/// is detected on loopback before this app writes to its data directory (AC-108, AC-130, SEC-c).
struct ForeignBackendSheet: View {
    let findings: [ForeignBackendFinding]
    let policy: StartAnywayPolicy
    let onCheckAgain: () -> Void
    let onQuit: () -> Void
    let onStartAnyway: (String) -> Void

    @State private var confirmationText: String = ""
    @State private var showStartAnywayField: Bool = false

    private var canConfirm: Bool {
        InstanceGuardPolicy.canConfirmStartAnyway(policy: policy, typedText: confirmationText)
    }

    private var isStartAnywayDisabled: Bool {
        switch policy {
        case .allowedWithTypedConfirmation:
            return false
        case .disabledSameRecorderHost, .disabledRecorderLocked:
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                StatusPill(
                    "INSTANCE GUARD",
                    foreground: Color.sentinelLiveRed,
                    background: Color.sentinelLiveRed.opacity(0.18)
                )
                Spacer()
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Another Sentinel Eye backend is already running")
                    .font(.system(size: DesignTokens.Typography.title, weight: .semibold))
                    .foregroundStyle(Color.sentinelTextPrimary)

                Text("Running two backends against the same Hikvision recorder can lock your recorder account. Quit the other instance first, or check again once it stops.")
                    .font(.system(size: DesignTokens.Typography.body))
                    .foregroundStyle(Color.sentinelTextMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                ForEach(Array(findings.enumerated()), id: \.offset) { _, finding in
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Text(finding.kind == .backendStatus ? "Sentinel Eye API" : "go2rtc API")
                            .font(.system(size: DesignTokens.Typography.body, weight: .medium))
                            .foregroundStyle(Color.sentinelTextPrimary)
                        Spacer()
                        StatusPill("port \(finding.port)")
                    }
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .padding(.vertical, DesignTokens.Spacing.sm)
                    .background(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                            .fill(Color.sentinelGraphitePanel2)
                    )
                }
            }

            policyNotice

            if showStartAnywayField, case let .allowedWithTypedConfirmation(requiredPhrase) = policy {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("Type \(requiredPhrase) exactly to continue:")
                        .font(.system(size: DesignTokens.Typography.micro, weight: .semibold))
                        .foregroundStyle(Color.sentinelTextMuted)

                    TextField(requiredPhrase, text: $confirmationText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: DesignTokens.Typography.body, design: .monospaced))
                        .accessibilityIdentifier("instanceGuard.confirmPhraseField")
                }
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button("Quit", action: onQuit)
                    .buttonStyle(SentinelSecondaryButtonStyle())
                    .accessibilityIdentifier("instanceGuard.quitButton")

                Button("Check again", action: onCheckAgain)
                    .buttonStyle(SentinelPrimaryButtonStyle())
                    .accessibilityIdentifier("instanceGuard.checkAgainButton")

                Spacer()

                if showStartAnywayField, case .allowedWithTypedConfirmation = policy {
                    Button("Confirm Start anyway") {
                        onStartAnyway(confirmationText)
                    }
                    .buttonStyle(SentinelGhostButtonStyle())
                    .disabled(!canConfirm)
                    .opacity(canConfirm ? 1.0 : 0.45)
                    .accessibilityIdentifier("instanceGuard.confirmStartAnywayButton")
                } else {
                    Button("Start anyway") {
                        showStartAnywayField = true
                    }
                    .buttonStyle(SentinelGhostButtonStyle())
                    .disabled(isStartAnywayDisabled)
                    .opacity(isStartAnywayDisabled ? 0.45 : 1.0)
                    .accessibilityIdentifier("instanceGuard.startAnywayButton")
                }
            }
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(width: 520)
        .background(Color.sentinelGraphitePanel)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("instanceGuard.foreignBackendSheet")
        .onChange(of: policy) { _, _ in
            showStartAnywayField = false
            confirmationText = ""
        }
    }

    @ViewBuilder
    private var policyNotice: some View {
        switch policy {
        case .disabledRecorderLocked:
            Text("Start anyway is disabled because a recorder authentication lockout marker (recorder_auth_failed.json) is present.")
                .font(.system(size: DesignTokens.Typography.micro, weight: .medium))
                .foregroundStyle(Color.sentinelLiveRed)
                .fixedSize(horizontal: false, vertical: true)
        case let .disabledSameRecorderHost(host):
            Text("Start anyway is disabled because the other backend is polling the same recorder (\(host)).")
                .font(.system(size: DesignTokens.Typography.micro, weight: .medium))
                .foregroundStyle(Color.sentinelLiveRed)
                .fixedSize(horizontal: false, vertical: true)
        case .allowedWithTypedConfirmation:
            Text("If you are certain the other instance uses a different recorder, you can override after typing the confirmation phrase.")
                .font(.system(size: DesignTokens.Typography.micro))
                .foregroundStyle(Color.sentinelTextMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Non-blocking banner shown when a foreign backend appears during a 30 s periodic re-probe.
struct ForeignBackendBanner: View {
    let message: String
    let onStopVideoEngine: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        GlassSurface(name: "foreignBackendBanner", cornerRadius: DesignTokens.Radius.md) {
            HStack(spacing: DesignTokens.Spacing.md) {
                StatusPill(
                    "CONFLICT",
                    foreground: Color.sentinelLiveRed,
                    background: Color.sentinelLiveRed.opacity(0.18)
                )

                Text(message)
                    .font(.system(size: DesignTokens.Typography.body))
                    .foregroundStyle(Color.sentinelTextPrimary)
                    .lineLimit(2)

                Spacer(minLength: DesignTokens.Spacing.sm)

                Button("Stop my video engine", action: onStopVideoEngine)
                    .buttonStyle(SentinelSecondaryButtonStyle())
                    .accessibilityIdentifier("instanceGuard.stopVideoEngineButton")

                Button("Dismiss", action: onDismiss)
                    .buttonStyle(SentinelGhostButtonStyle())
                    .accessibilityIdentifier("instanceGuard.dismissBannerButton")
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("instanceGuard.periodicBanner")
    }
}

/// S1 port-in-use error view formatted with `PortInUseParser.message(port:holders:)` (AC-109).
struct PortInUseErrorView: View {
    let port: UInt16
    let holders: [PortHolder]
    var onRetry: (() -> Void)?
    var onQuit: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            StatusPill(
                "PORT IN USE",
                foreground: Color.sentinelLiveRed,
                background: Color.sentinelLiveRed.opacity(0.18)
            )

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(PortInUseParser.message(port: port, holders: holders))
                    .font(.system(size: DesignTokens.Typography.title, weight: .semibold))
                    .foregroundStyle(Color.sentinelTextPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("Stop the process using port \(port) or turn off LAN access in Settings, then try again.")
                    .font(.system(size: DesignTokens.Typography.body))
                    .foregroundStyle(Color.sentinelTextMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !holders.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    ForEach(Array(holders.enumerated()), id: \.offset) { _, holder in
                        HStack {
                            Text(holder.command)
                                .font(.system(size: DesignTokens.Typography.body, weight: .medium))
                                .foregroundStyle(Color.sentinelTextPrimary)
                            Spacer()
                            StatusPill("pid \(holder.pid)")
                        }
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .padding(.vertical, DesignTokens.Spacing.sm)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                                .fill(Color.sentinelGraphitePanel2)
                        )
                    }
                }
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                if let onQuit {
                    Button("Quit", action: onQuit)
                        .buttonStyle(SentinelSecondaryButtonStyle())
                }
                if let onRetry {
                    Button("Retry", action: onRetry)
                        .buttonStyle(SentinelPrimaryButtonStyle())
                }
            }
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(maxWidth: 480)
        .background(Color.sentinelGraphitePanel)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("instanceGuard.portInUseView")
    }
}
