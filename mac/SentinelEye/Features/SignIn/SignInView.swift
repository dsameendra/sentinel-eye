// Native macOS sign-in and 2FA screens styled with DesignSystem tokens (U-27).
// Supports credentials step, 6-digit TOTP / xxxx-xxxx recovery code step,
// rate-limit countdown banner, AC-234 Keychain warning, and focus management.

import AppKit
import SentinelCore
import SwiftUI

public struct SignInView: View {
    @Bindable private var store: SessionStore

    @State private var username: String = ""
    @State private var password: String = ""
    @State private var twoFactorCode: String = ""
    @FocusState private var focusedField: SignInFocusField?

    private let notice: String?
    private let onReset: (() -> Void)?
    private let onCancel: (() -> Void)?

    /// - Parameters:
    ///   - notice: a problem that isn't about the credentials, such as a refused reset.
    ///   - onReset: starts "Reset sign-in"; nil when this app doesn't own the backend.
    ///   - onCancel: returns to a trusted-network session; nil when there is none.
    public init(
        store: SessionStore,
        notice: String? = nil,
        onReset: (() -> Void)? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        self.store = store
        self.notice = notice
        self.onReset = onReset
        self.onCancel = onCancel
    }

    public var body: some View {
        ZStack {
            Color.sentinelGraphiteBg
                .ignoresSafeArea()

            VStack(spacing: DesignTokens.Spacing.lg) {
                header

                if let warning = store.storageWarning {
                    banner(text: warning, tint: .sentinelAccentBlueText, icon: "exclamationmark.triangle.fill")
                }

                if let notice {
                    banner(text: notice, tint: .sentinelAccentBlueText, icon: "info.circle.fill")
                        .accessibilityIdentifier("signin.notice")
                }

                Group {
                    switch store.signInState.step {
                    case .credentials, .signInOff, .authenticated:
                        credentialsCard
                    case let .twoFactor(useRecoveryCode):
                        twoFactorCard(useRecoveryCode: useRecoveryCode)
                    }
                }
                .frame(maxWidth: 380)

                HStack(spacing: DesignTokens.Spacing.md) {
                    if let onCancel {
                        Button("Cancel", action: onCancel)
                            .buttonStyle(SentinelGhostButtonStyle())
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("signin.cancel")
                    }
                    if let onReset {
                        Button("Can't sign in? Reset sign-in…", action: onReset)
                            .buttonStyle(SentinelGhostButtonStyle())
                            .accessibilityIdentifier("signin.reset")
                    }
                }
            }
            .padding(DesignTokens.Spacing.xl)
        }
        .onAppear {
            focusedField = store.signInState.focusField ?? .username
        }
        .onChange(of: store.signInState.focusField) { _, newFocus in
            if let newFocus {
                focusedField = newFocus
            }
        }
        .onChange(of: store.signInState.selectPassword) { _, shouldSelect in
            if shouldSelect {
                focusedField = .password
                Task { @MainActor in
                    await Task.yield()
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }
            }
        }
        .onChange(of: store.signInState.step) { oldStep, newStep in
            if case .credentials = oldStep, newStep != .credentials {
                password = ""
            }
            if case .credentials = newStep {
                twoFactorCode = ""
            }
        }
    }

    private var header: some View {
        VStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "shield.checkered")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(Color.sentinelAccentBlue)
                .accessibilityHidden(true)

            Text("Sentinel Eye")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)

            Text(subtitleText)
                .font(.system(size: DesignTokens.Typography.body))
                .foregroundStyle(Color.sentinelTextMuted)
                .multilineTextAlignment(.center)
        }
    }

    private var subtitleText: String {
        switch store.signInState.step {
        case .twoFactor(useRecoveryCode: true):
            return "Enter one of your recovery codes"
        case .twoFactor(useRecoveryCode: false):
            return "Enter the 6-digit code from your authenticator app"
        default:
            return "Sign in to access your cameras and recordings"
        }
    }

    private var credentialsCard: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Username")
                    .font(.system(size: DesignTokens.Typography.label, weight: .medium))
                    .foregroundStyle(Color.sentinelTextMuted)

                TextField("Username", text: $username)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.username)
                    .focused($focusedField, equals: .username)
                    .onSubmit {
                        focusedField = .password
                    }
                    .accessibilityIdentifier("signin.username")
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Password")
                    .font(.system(size: DesignTokens.Typography.label, weight: .medium))
                    .foregroundStyle(Color.sentinelTextMuted)

                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.password)
                    .focused($focusedField, equals: .password)
                    .onSubmit {
                        submitCredentials()
                    }
                    .accessibilityIdentifier("signin.password")
            }

            if let errorMessage = store.signInState.errorMessage {
                banner(
                    text: errorMessage,
                    tint: store.signInState.rateLimit != nil ? .sentinelAccentBlueText : .sentinelLiveRed,
                    icon: store.signInState.rateLimit != nil ? "clock.fill" : "exclamationmark.circle.fill"
                )
                .accessibilityIdentifier("signin.error")
            }

            Button {
                submitCredentials()
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    if store.isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("Sign in")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(SentinelPrimaryButtonStyle())
            .disabled(store.isSubmitDisabled())
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("signin.submit")
        }
        .padding(DesignTokens.Spacing.lg)
        .glassSurface(name: "signin.credentials", cornerRadius: DesignTokens.Radius.lg)
    }

    private func twoFactorCard(useRecoveryCode: Bool) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(useRecoveryCode ? "Recovery code" : "Verification code")
                    .font(.system(size: DesignTokens.Typography.label, weight: .medium))
                    .foregroundStyle(Color.sentinelTextMuted)

                TextField(useRecoveryCode ? "xxxx-xxxx" : "123456", text: $twoFactorCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: DesignTokens.Typography.body).monospaced())
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .twoFactorCode)
                    .onSubmit {
                        submitTwoFactor(useRecoveryCode: useRecoveryCode)
                    }
                    .accessibilityIdentifier("signin.twoFactorCode")
            }

            if let errorMessage = store.signInState.errorMessage {
                banner(
                    text: errorMessage,
                    tint: store.signInState.rateLimit != nil ? .sentinelAccentBlueText : .sentinelLiveRed,
                    icon: store.signInState.rateLimit != nil ? "clock.fill" : "exclamationmark.circle.fill"
                )
                .accessibilityIdentifier("signin.error")
            }

            Button {
                submitTwoFactor(useRecoveryCode: useRecoveryCode)
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    if store.isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("Verify")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(SentinelPrimaryButtonStyle())
            .disabled(store.isSubmitDisabled())
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("signin.verify")

            HStack {
                Button("Back") {
                    twoFactorCode = ""
                    store.backToCredentials()
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .accessibilityIdentifier("signin.back")

                Spacer()

                Button(useRecoveryCode ? "Use authenticator code" : "Use recovery code") {
                    twoFactorCode = ""
                    store.switchRecoveryMode(!useRecoveryCode)
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .accessibilityIdentifier("signin.toggleRecovery")
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .glassSurface(name: "signin.twoFactor", cornerRadius: DesignTokens.Radius.lg)
    }

    private func banner(text: String, tint: Color, icon: String) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.xs) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: DesignTokens.Typography.label))
                .foregroundStyle(Color.sentinelTextPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(DesignTokens.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                .fill(Color.sentinelGraphitePanel2)
        )
    }

    private func submitCredentials() {
        let user = username
        let pass = password
        Task {
            await store.submitCredentials(username: user, password: pass)
        }
    }

    private func submitTwoFactor(useRecoveryCode: Bool) {
        let code = twoFactorCode
        Task {
            await store.submitTwoFactor(code: code, useRecoveryCode: useRecoveryCode)
        }
    }
}
