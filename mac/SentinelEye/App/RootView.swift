// Shows the one screen `LaunchFlow` asks for, plus what may lie on top of the shell: the restart notice and the
// warning that another Sentinel Eye appeared.

import SentinelCore
import SwiftUI

struct RootView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ZStack(alignment: .top) {
            Color.sentinelGraphiteBg
                .ignoresSafeArea()

            screen
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .disabled(model.flow.isRestarting)

            VStack(spacing: DesignTokens.Spacing.sm) {
                if model.flow.isRestarting {
                    RestartingBanner()
                }
                if let instanceGuard = model.instanceGuard {
                    ForeignBackendBannerHost(instanceGuard: instanceGuard)
                }
            }
            .padding(DesignTokens.Spacing.md)
        }
        // Setup of a required second factor can't be closed away (AC-206).
        .windowDismissBehavior(model.screen == .forcedTwoFactor ? .disabled : .automatic)
        .onAppear {
            model.openMainWindow = { openWindow(id: AppWindowID.main) }
        }
    }

    @ViewBuilder
    private var screen: some View {
        switch model.screen {
        case let .starting(progress):
            LaunchProgressView(progress: progress)
        case let .foreignBackend(findings, policy):
            ForeignBackendSheet(
                findings: findings,
                policy: policy,
                onCheckAgain: { model.retry() },
                onQuit: quit,
                onStartAnyway: { model.startAnyway(typedText: $0) }
            )
        case .alreadyRunning:
            LaunchFailureView(
                title: "Sentinel Eye is already running",
                message: "Another copy is using the same data. Switch to it, or quit it and try again.",
                onRetry: { model.retry() },
                onQuit: quit
            )
        case let .portInUse(port, holders):
            PortInUseErrorView(port: port, holders: holders, onRetry: { model.retry() }, onQuit: quit)
        case let .failed(failure):
            LaunchFailureView(
                title: failure.title,
                message: failure.message,
                logTail: failure.logTail,
                onRetry: { model.retry() },
                onQuit: quit
            )
        case .engineStopped:
            LaunchFailureView(
                title: "The video engine is stopped",
                message: "Live view, playback and events need it. Your recorder keeps recording.",
                retryTitle: "Start video engine",
                onRetry: { model.retry() },
                onQuit: quit
            )
        case .signIn:
            SignInView(
                store: model.session,
                notice: model.signInNotice,
                onReset: model.canResetSignIn ? { model.requestReset() } : nil,
                onCancel: model.flow.canCancelSignIn ? { model.cancelSignIn() } : nil
            )
        case .forcedTwoFactor:
            if let controller = model.twoFactor {
                ForcedTwoFactorScreen(controller: controller)
            }
        case .resetSignIn:
            if let configuration = model.resetConfiguration {
                ResetSignInSheet(configuration: configuration, onDismiss: { model.finishReset() })
            }
        case .shell:
            ShellView(context: model.context)
        }
    }

    private func quit() {
        AppDelegate.quit()
    }
}

private struct ForeignBackendBannerHost: View {
    @ObservedObject var instanceGuard: InstanceGuard

    var body: some View {
        if instanceGuard.bannerActive {
            ForeignBackendBanner(
                message: instanceGuard.bannerMessage,
                onStopVideoEngine: instanceGuard.stopMyVideoEngine,
                onDismiss: instanceGuard.dismissBanner
            )
        }
    }
}
