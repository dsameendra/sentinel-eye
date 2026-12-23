// S1 launch cards: starting, and every failure that isn't about another backend or a busy port.

import SentinelCore
import SwiftUI

struct LaunchProgressView: View {
    let progress: LaunchProgress

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            ProgressView()
                .controlSize(.large)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: DesignTokens.Typography.body))
                .foregroundStyle(Color.sentinelTextMuted)
                .accessibilityIdentifier("launch.status")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("launch.starting")
    }

    private var message: String {
        switch progress {
        case .checking, .engine, .connecting: "Starting the video engine…"
        case .stoppingForReset: "Stopping the video engine…"
        }
    }
}

struct LaunchFailureView: View {
    let title: String
    let message: String
    var logTail = ""
    var retryTitle = "Try again"
    var quitTitle = "Quit"
    let onRetry: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            Text(title)
                .font(.system(size: DesignTokens.Typography.title, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("launch.error.title")
            Text(message)
                .font(.system(size: DesignTokens.Typography.body))
                .foregroundStyle(Color.sentinelTextMuted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("launch.error.message")

            if !logTail.isEmpty {
                ScrollView {
                    Text(logTail)
                        .font(.system(size: DesignTokens.Typography.micro).monospaced())
                        .foregroundStyle(Color.sentinelTextMuted)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
                .padding(DesignTokens.Spacing.sm)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                        .fill(Color.sentinelGraphitePanel2)
                )
                .accessibilityIdentifier("launch.error.log")
            }

            HStack {
                Button(quitTitle, action: onQuit)
                    .buttonStyle(SentinelGhostButtonStyle())
                    .accessibilityIdentifier("launch.quit")
                Spacer()
                Button(retryTitle, action: onRetry)
                    .buttonStyle(SentinelPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("launch.retry")
            }
        }
        .padding(DesignTokens.Spacing.xl)
        .frame(maxWidth: 520)
        .background(Color.sentinelGraphitePanel)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("launch.error")
    }
}

struct RestartingBanner: View {
    var body: some View {
        GlassSurface(name: "restarting", cornerRadius: DesignTokens.Radius.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text("Restarting video engine")
                    .font(.system(size: DesignTokens.Typography.small))
                    .foregroundStyle(Color.sentinelTextPrimary)
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.sm)
        }
        .accessibilityIdentifier("launch.restarting")
    }
}
