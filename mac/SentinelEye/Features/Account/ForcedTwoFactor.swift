// Non-dismissible native SwiftUI modal for forced two-factor enrolment
// (U-57, AC-206, F-010, P-008, B-013).
// Never log otpauth URIs, TOTP secrets, verification codes, or recovery codes.

import AppKit
import CoreImage.CIFilterBuiltins
import Darwin
import SentinelCore
import SwiftUI
import UniformTypeIdentifiers

public struct ForcedTwoFactorModalView: View {
    private let state: ForcedTwoFactorState
    private let onEvent: (ForcedTwoFactorEvent) -> Void

    @State private var verificationCode: String = ""
    @State private var hasCheckedSavedCodes: Bool = false
    @State private var copiedSecret: Bool = false
    @State private var copiedRecoveryCodes: Bool = false
    @State private var savedRecoveryCodes: Bool = false
    @State private var downloadError: String?
    @FocusState private var isCodeFieldFocused: Bool

    public init(
        state: ForcedTwoFactorState,
        onEvent: @escaping (ForcedTwoFactorEvent) -> Void
    ) {
        self.state = state
        self.onEvent = onEvent
    }

    private var dismissDisabled: Bool {
        ForcedTwoFactorCore.isInteractiveDismissDisabled(step: state.step)
    }

    public var body: some View {
        ZStack {
            Color.sentinelGraphiteBg
                .opacity(0.88)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    onEvent(.dismissAttempt(.scrimClick))
                }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                header

                switch state.step {
                case let .setup(otpauthURI, secret):
                    setupStep(otpauthURI: otpauthURI, secret: secret)
                case .verify:
                    verifyStep
                case let .recoveryCodes(codes):
                    recoveryCodesStep(codes: codes)
                case .complete:
                    terminalStep(
                        title: "Two-factor authentication enabled",
                        message: "Your account is now protected. Opening Sentinel Eye..."
                    )
                case .signedOut:
                    terminalStep(
                        title: "Signed out",
                        message: "Return to sign-in to access Sentinel Eye."
                    )
                }
            }
            .padding(DesignTokens.Spacing.xl)
            .frame(maxWidth: 460)
            .glassSurface(name: "forcedTwoFactor.modal", cornerRadius: DesignTokens.Radius.lg)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("forced2fa.modal")

            if dismissDisabled {
                Button("") {
                    onEvent(.dismissAttempt(.closeCommand))
                }
                .keyboardShortcut("w", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
        .interactiveDismissDisabled(dismissDisabled)
        .onExitCommand {
            onEvent(.dismissAttempt(.escape))
        }
        .onChange(of: state.step) { oldStep, newStep in
            if case .verify = oldStep, case .verify = newStep {
                return
            }
            if case .verify = oldStep {
                verificationCode = ""
            }
            if case .verify = newStep {
                isCodeFieldFocused = true
            }
            if case .recoveryCodes = newStep {
                hasCheckedSavedCodes = state.hasAcknowledgedRecoveryCodes
            }
            copiedSecret = false
            copiedRecoveryCodes = false
            savedRecoveryCodes = false
            downloadError = nil
        }
        .onAppear {
            if case .verify = state.step {
                isCodeFieldFocused = true
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.sentinelAccentBlue)
                    .accessibilityHidden(true)

                Text(headerTitle)
                    .font(.system(size: DesignTokens.Typography.title, weight: .semibold))
                    .foregroundStyle(Color.sentinelTextPrimary)
            }

            Text(headerSubtitle)
                .font(.system(size: DesignTokens.Typography.body))
                .foregroundStyle(Color.sentinelTextMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var headerTitle: String {
        switch state.step {
        case .setup:
            return "Set up two-factor authentication"
        case .verify:
            return "Verify authenticator code"
        case .recoveryCodes:
            return "Save your recovery codes"
        case .complete:
            return "Two-factor setup complete"
        case .signedOut:
            return "Signed out"
        }
    }

    private var headerSubtitle: String {
        switch state.step {
        case .setup:
            return "Your account requires two-factor authentication before you can use Sentinel Eye. Scan this QR code or enter the setup key in your authenticator app."
        case .verify:
            return "Enter the 6-digit code shown in your authenticator app to finish setup."
        case .recoveryCodes:
            return "Store these single-use recovery codes somewhere safe. You will need them if you lose access to your authenticator app."
        case .complete:
            return "Setup is complete."
        case .signedOut:
            return "You can sign in again whenever you are ready."
        }
    }

    private func setupStep(otpauthURI: String, secret: String) -> some View {
        let groupedSecret = ForcedTwoFactorCore.formatSecretInGroups(secret)

        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            if let qrImage = Self.makeQRCodeImage(from: otpauthURI) {
                HStack {
                    Spacer()
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 180, height: 180)
                        .padding(DesignTokens.Spacing.sm)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                                .fill(Color.white)
                        )
                        .accessibilityLabel("Two-factor authentication QR code")
                        .accessibilityIdentifier("forced2fa.qrCode")
                    Spacer()
                }
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Setup key")
                    .font(.system(size: DesignTokens.Typography.label, weight: .medium))
                    .foregroundStyle(Color.sentinelTextMuted)

                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text(groupedSecret)
                        .font(.system(size: DesignTokens.Typography.body, weight: .medium).monospaced())
                        .foregroundStyle(Color.sentinelTextPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("forced2fa.secret")

                    Button(copiedSecret ? "Copied" : "Copy") {
                        let rawSecret = String(secret.uppercased().filter { !$0.isWhitespace })
                        copyToPasteboard(rawSecret)
                        copiedSecret = true
                    }
                    .buttonStyle(SentinelGhostButtonStyle())
                    .accessibilityIdentifier("forced2fa.copySecret")
                }
                .padding(DesignTokens.Spacing.sm)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                        .fill(Color.sentinelGraphitePanel2)
                )
            }

            if let errorMessage = state.errorMessage {
                errorBanner(errorMessage)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button("Sign out") {
                    onEvent(.signOut)
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .accessibilityIdentifier("forced2fa.signOut")

                Spacer()

                Button("Continue") {
                    onEvent(.advanceToVerify)
                }
                .buttonStyle(SentinelPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("forced2fa.continueToVerify")
            }
        }
    }

    private var verifyStep: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("6-digit verification code")
                    .font(.system(size: DesignTokens.Typography.label, weight: .medium))
                    .foregroundStyle(Color.sentinelTextMuted)

                TextField("123456", text: $verificationCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: DesignTokens.Typography.body).monospaced())
                    .autocorrectionDisabled()
                    .focused($isCodeFieldFocused)
                    .onSubmit {
                        onEvent(.submitCode(verificationCode))
                    }
                    .accessibilityIdentifier("forced2fa.codeField")
            }

            if let errorMessage = state.errorMessage {
                errorBanner(errorMessage)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button("Back") {
                    onEvent(.backToSetup)
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .disabled(state.isSubmitting)
                .accessibilityIdentifier("forced2fa.back")

                Button("Sign out") {
                    onEvent(.signOut)
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .accessibilityIdentifier("forced2fa.signOut")

                Spacer()

                Button {
                    onEvent(.submitCode(verificationCode))
                } label: {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        if state.isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Turn on")
                    }
                }
                .buttonStyle(SentinelPrimaryButtonStyle())
                .disabled(state.isSubmitting)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("forced2fa.verify")
            }
        }
    }

    private func recoveryCodesStep(codes: [String]) -> some View {
        let exportText = ForcedTwoFactorCore.formatRecoveryCodesForExport(codes)

        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            LazyVGrid(
                columns: [GridItem(.flexible()), GridItem(.flexible())],
                alignment: .leading,
                spacing: DesignTokens.Spacing.xs
            ) {
                ForEach(Array(codes.enumerated()), id: \.offset) { _, code in
                    Text(code)
                        .font(.system(size: DesignTokens.Typography.body, weight: .medium).monospaced())
                        .foregroundStyle(Color.sentinelTextPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                        .background(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.xs, style: .continuous)
                                .fill(Color.sentinelGraphitePanel2)
                        )
                }
            }
            .accessibilityIdentifier("forced2fa.recoveryCodes")

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button(copiedRecoveryCodes ? "Copied recovery codes" : "Copy recovery codes") {
                    copyToPasteboard(exportText)
                    copiedRecoveryCodes = true
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .accessibilityIdentifier("forced2fa.copyRecoveryCodes")

                Button(savedRecoveryCodes ? "Downloaded codes" : "Download codes") {
                    downloadRecoveryCodes(exportText)
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .accessibilityIdentifier("forced2fa.downloadRecoveryCodes")

                Spacer()
            }

            if let downloadError {
                errorBanner(downloadError)
            }

            Toggle(isOn: $hasCheckedSavedCodes) {
                Text("I have saved these recovery codes in a safe place.")
                    .font(.system(size: DesignTokens.Typography.small))
                    .foregroundStyle(Color.sentinelTextPrimary)
            }
            .toggleStyle(.checkbox)
            .disabled(state.isSubmitting)
            .accessibilityIdentifier("forced2fa.acknowledgeToggle")

            if let errorMessage = state.errorMessage {
                errorBanner(errorMessage)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button("Sign out") {
                    onEvent(.signOut)
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .accessibilityIdentifier("forced2fa.signOut")

                Spacer()

                Button {
                    onEvent(.acknowledgeRecoveryCodes)
                } label: {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        if state.isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Continue")
                    }
                }
                .buttonStyle(SentinelPrimaryButtonStyle())
                .disabled(!hasCheckedSavedCodes || state.isSubmitting)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("forced2fa.continue")
            }
        }
    }

    private func terminalStep(title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text(title)
                .font(.system(size: DesignTokens.Typography.body, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
            Text(message)
                .font(.system(size: DesignTokens.Typography.small))
                .foregroundStyle(Color.sentinelTextMuted)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Color.sentinelLiveRed)
                .accessibilityHidden(true)
            Text(message)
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
        .accessibilityIdentifier("forced2fa.error")
    }

    private func copyToPasteboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let item = NSPasteboardItem()
        item.setString(value, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        guard pasteboard.writeObjects([item]) else {
            return
        }

        let capturedChangeCount = pasteboard.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            if NSPasteboard.general.changeCount == capturedChangeCount {
                NSPasteboard.general.clearContents()
            }
        }
    }

    @MainActor
    private func downloadRecoveryCodes(_ exportText: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "sentinel-eye-recovery-codes.txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        do {
            try Self.writePrivateFile(Data(exportText.utf8), to: url)
            downloadError = nil
            savedRecoveryCodes = true
        } catch {
            savedRecoveryCodes = false
            downloadError = "Could not save recovery codes."
        }
    }

    private static func writePrivateFile(_ data: Data, to url: URL) throws {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }
        _ = Darwin.fchmod(fd, 0o600)

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, baseAddress.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
                remaining -= written
            }
        }
    }

    private static func makeQRCodeImage(from uri: String) -> NSImage? {
        let data = Data(uri.utf8)
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else {
            return nil
        }
        let transform = CGAffineTransform(scaleX: 8, y: 8)
        let scaled = outputImage.transformed(by: transform)
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
