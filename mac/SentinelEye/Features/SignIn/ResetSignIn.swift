// Native SwiftUI Reset Sign-in sheet with LocalAuthentication gate and Foundation.Process runner (U-60).
// Calls canonical launch.py bootstrap via ResetRunner; passwords travel strictly over stdin pipes.

import Foundation
import LocalAuthentication
import SentinelCore
import SwiftUI

public struct LocalUserAuthenticator: ResetUserAuthenticating, Sendable {
    public init() {}

    public func authenticate(reason: String) async -> ResetUserAuthOutcome {
        let context = LAContext()
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            return .failed(reason: authError?.localizedDescription ?? "Device authentication is unavailable.")
        }

        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .authenticated : .failed(reason: "Authentication was not granted.")
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel:
                return .cancelled
            default:
                return .failed(reason: error.localizedDescription)
            }
        } catch {
            return .failed(reason: error.localizedDescription)
        }
    }
}

public struct FoundationResetProcessRunner: ResetProcessRunning, Sendable {
    public init() {}

    public func run(_ invocation: ResetProcessInvocation) async throws -> ResetProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: invocation.executablePath)
        process.arguments = invocation.arguments
        process.environment = invocation.environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdinPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = stdinPipe

        let state = ProcessOutputState()
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        return try await withCheckedThrowingContinuation { continuation in
            let drainGroup = DispatchGroup()
            drainGroup.enter() // stdout EOF
            drainGroup.enter() // stderr EOF
            drainGroup.enter() // process termination

            stdoutHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    if state.markStdoutClosed() {
                        drainGroup.leave()
                    }
                } else {
                    state.appendStdout(chunk)
                }
            }
            stderrHandle.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    if state.markStderrClosed() {
                        drainGroup.leave()
                    }
                } else {
                    state.appendStderr(chunk)
                }
            }

            let finishOnce: @Sendable (Int32) -> Void = { exitCode in
                state.cancelTimers()
                let snapshot = state.snapshot()
                let result = ResetProcessResult(
                    exitCode: exitCode,
                    stdout: String(decoding: snapshot.stdout, as: UTF8.self),
                    stderr: String(decoding: snapshot.stderr, as: UTF8.self),
                    timedOut: snapshot.timedOut
                )
                if state.tryFinish() {
                    continuation.resume(returning: result)
                }
            }

            process.terminationHandler = { finished in
                state.cancelTimers()
                state.setExitCode(finished.terminationStatus)
                drainGroup.leave()

                // Guard against an inherited fd in a grandchild process keeping stdout/stderr open.
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                    if state.markStdoutClosed() {
                        stdoutHandle.readabilityHandler = nil
                        drainGroup.leave()
                    }
                    if state.markStderrClosed() {
                        stderrHandle.readabilityHandler = nil
                        drainGroup.leave()
                    }
                }
            }

            drainGroup.notify(queue: DispatchQueue.global(qos: .utility)) {
                finishOnce(state.currentExitCode())
            }

            do {
                try process.run()
            } catch {
                state.cancelTimers()
                stdoutHandle.readabilityHandler = nil
                stderrHandle.readabilityHandler = nil
                try? stdinPipe.fileHandleForWriting.close()
                if state.tryFinish() {
                    continuation.resume(throwing: error)
                }
                if state.markStdoutClosed() { drainGroup.leave() }
                if state.markStderrClosed() { drainGroup.leave() }
                drainGroup.leave() // process termination
                return
            }

            let writer = stdinPipe.fileHandleForWriting
            if let stdinText = invocation.stdin {
                let payload = Data(stdinText.utf8)
                DispatchQueue.global(qos: .userInitiated).async {
                    // Prevent SIGPIPE from terminating the app if the child exits early.
                    _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                    do {
                        try writer.write(contentsOf: payload)
                    } catch {
                        // Process may have exited before reading stdin; exit code / stderr report failure.
                    }
                    try? writer.close()
                }
            } else {
                try? writer.close()
            }

            let rawTimeout = invocation.timeoutSeconds.isFinite
                ? invocation.timeoutSeconds
                : ResetRunnerConfiguration.defaultTimeoutSeconds
            let boundedTimeout = min(max(rawTimeout, 0.1), 300.0)
            let timeoutItem = DispatchWorkItem { [weak process] in
                guard !state.isFinished, let process, process.isRunning else { return }
                state.markTimedOut()
                process.terminate()
                let pid = process.processIdentifier
                let killItem = DispatchWorkItem { [weak process] in
                    guard !state.isFinished, let process, process.isRunning, pid > 0 else { return }
                    kill(pid, SIGKILL)
                }
                state.setKillItem(killItem)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0, execute: killItem)
            }
            state.setTimeoutItem(timeoutItem)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + boundedTimeout, execute: timeoutItem)
        }
    }
}

private final class ProcessOutputState: @unchecked Sendable {
    static let maxBufferedBytes = 1024 * 1024

    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()
    private var stdoutClosed = false
    private var stderrClosed = false
    private var exitCode: Int32 = -1
    private var timedOut = false
    private var finished = false
    private var timeoutItem: DispatchWorkItem?
    private var killItem: DispatchWorkItem?

    func appendStdout(_ data: Data) {
        lock.withLock {
            let remaining = Self.maxBufferedBytes - stdout.count
            if remaining > 0 {
                stdout.append(data.prefix(remaining))
            }
        }
    }

    func appendStderr(_ data: Data) {
        lock.withLock {
            let remaining = Self.maxBufferedBytes - stderr.count
            if remaining > 0 {
                stderr.append(data.prefix(remaining))
            }
        }
    }

    func markStdoutClosed() -> Bool {
        lock.withLock {
            if stdoutClosed { return false }
            stdoutClosed = true
            return true
        }
    }

    func markStderrClosed() -> Bool {
        lock.withLock {
            if stderrClosed { return false }
            stderrClosed = true
            return true
        }
    }

    func setExitCode(_ code: Int32) {
        lock.withLock {
            exitCode = code
        }
    }

    func currentExitCode() -> Int32 {
        lock.withLock { exitCode }
    }

    func markTimedOut() {
        lock.withLock {
            timedOut = true
        }
    }

    func setTimeoutItem(_ item: DispatchWorkItem) {
        lock.withLock {
            if finished {
                item.cancel()
            } else {
                timeoutItem = item
            }
        }
    }

    func setKillItem(_ item: DispatchWorkItem) {
        lock.withLock {
            if finished {
                item.cancel()
            } else {
                killItem = item
            }
        }
    }

    func cancelTimers() {
        lock.withLock {
            timeoutItem?.cancel()
            timeoutItem = nil
            killItem?.cancel()
            killItem = nil
        }
    }

    var isFinished: Bool {
        lock.withLock { finished }
    }

    func tryFinish() -> Bool {
        lock.withLock {
            if finished { return false }
            finished = true
            return true
        }
    }

    func snapshot() -> (stdout: Data, stderr: Data, timedOut: Bool) {
        lock.withLock {
            (stdout: stdout, stderr: stderr, timedOut: timedOut)
        }
    }
}

/// Reset sign-in sheet for listing accounts, resetting a password, or disabling 2FA.
///
/// AC-233 lifecycle contract: the presenting S2 flow owns stopping the backend before
/// presenting this sheet and restarting it inside `onDismiss`.
public struct ResetSignInSheet: View {
    private let runner: ResetRunner
    private let onDismiss: () -> Void

    @State private var accounts: [ResetAccount] = []
    @State private var selectedUsername: String = ""
    @State private var newPassword: String = ""
    @State private var confirmPassword: String = ""
    @State private var isBusy: Bool = false
    @State private var hasLoadedAccounts: Bool = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    public init(runner: ResetRunner, onDismiss: @escaping () -> Void) {
        self.runner = runner
        self.onDismiss = onDismiss
    }

    public init(
        configuration: ResetRunnerConfiguration,
        onDismiss: @escaping () -> Void
    ) {
        self.runner = ResetRunner(
            configuration: configuration,
            authenticator: LocalUserAuthenticator(),
            processRunner: FoundationResetProcessRunner()
        )
        self.onDismiss = onDismiss
    }

    private var selectedAccount: ResetAccount? {
        accounts.first { $0.username == selectedUsername }
    }

    public var body: some View {
        ZStack {
            Color.sentinelGraphiteBg
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                header

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    accountSection
                    Divider()
                    resetPasswordSection

                    if let errorMessage {
                        feedbackBanner(
                            text: errorMessage,
                            tint: .sentinelLiveRed,
                            icon: "exclamationmark.circle.fill"
                        )
                        .accessibilityIdentifier("reset.error")
                    }

                    if let statusMessage {
                        feedbackBanner(
                            text: statusMessage,
                            tint: .sentinelArmedGreen,
                            icon: "checkmark.circle.fill"
                        )
                        .accessibilityIdentifier("reset.status")
                    }

                    footerActions
                }
                .padding(DesignTokens.Spacing.lg)
                .glassSurface(name: "reset.sheet", cornerRadius: DesignTokens.Radius.lg)
            }
            .padding(DesignTokens.Spacing.xl)
            .frame(width: 440)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reset.container")
        .onDisappear {
            newPassword = ""
            confirmPassword = ""
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text("Reset sign-in")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)

            Text("Requires macOS authentication to list accounts, reset a password, or turn off two-factor authentication.")
                .font(.system(size: DesignTokens.Typography.label))
                .foregroundStyle(Color.sentinelTextMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack {
                Text("Account")
                    .font(.system(size: DesignTokens.Typography.label, weight: .medium))
                    .foregroundStyle(Color.sentinelTextMuted)

                Spacer()

                Button(hasLoadedAccounts ? "Refresh accounts" : "Load accounts") {
                    Task { await loadAccounts() }
                }
                .buttonStyle(SentinelGhostButtonStyle())
                .disabled(isBusy)
                .accessibilityIdentifier("reset.loadAccounts")
            }

            if accounts.isEmpty {
                Text(hasLoadedAccounts ? "No accounts found." : "Authenticate to load local Sentinel Eye accounts.")
                    .font(.system(size: DesignTokens.Typography.label))
                    .foregroundStyle(Color.sentinelTextMuted)
            } else {
                Picker("Account", selection: $selectedUsername) {
                    ForEach(accounts, id: \.username) { account in
                        Text(accountLabel(account))
                            .tag(account.username)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityIdentifier("reset.accountPicker")
            }
        }
    }

    private var resetPasswordSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("New password")
                    .font(.system(size: DesignTokens.Typography.label, weight: .medium))
                    .foregroundStyle(Color.sentinelTextMuted)

                SecureField("At least \(ResetRunnerConfiguration.minimumPasswordLength) characters", text: $newPassword)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("reset.newPassword")
            }

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("Confirm password")
                    .font(.system(size: DesignTokens.Typography.label, weight: .medium))
                    .foregroundStyle(Color.sentinelTextMuted)

                SecureField("Re-enter new password", text: $confirmPassword)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("reset.confirmPassword")
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button {
                    Task { await performResetPassword() }
                } label: {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        if isBusy {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Reset password")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(SentinelPrimaryButtonStyle())
                .disabled(isBusy || selectedUsername.isEmpty || newPassword.isEmpty || confirmPassword.isEmpty)
                .accessibilityIdentifier("reset.submitPassword")

                if let account = selectedAccount, account.hasTwoFactor {
                    Button("Disable 2FA") {
                        Task { await performDisableTwoFactor() }
                    }
                    .buttonStyle(SentinelGhostButtonStyle())
                    .disabled(isBusy)
                    .accessibilityIdentifier("reset.disableTwoFactor")
                }
            }
        }
    }

    private var footerActions: some View {
        HStack {
            Spacer()
            Button("Done") {
                newPassword = ""
                confirmPassword = ""
                onDismiss()
            }
            .buttonStyle(SentinelGhostButtonStyle())
            .disabled(isBusy)
            .accessibilityIdentifier("reset.done")
        }
    }

    private func feedbackBanner(text: String, tint: Color, icon: String) -> some View {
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

    private func accountLabel(_ account: ResetAccount) -> String {
        var tags: [String] = [account.role]
        if account.hasTwoFactor {
            tags.append("2FA on")
        }
        if account.isDisabled {
            tags.append("disabled")
        }
        return "\(account.username) (\(tags.joined(separator: ", ")))"
    }

    @MainActor
    private func loadAccounts() async {
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        do {
            let loaded = try await runner.listUsers()
            accounts = loaded
            hasLoadedAccounts = true
            if selectedUsername.isEmpty || !loaded.contains(where: { $0.username == selectedUsername }) {
                selectedUsername = loaded.first?.username ?? ""
            }
        } catch {
            errorMessage = error.description
        }
    }

    @MainActor
    private func performResetPassword() async {
        let user = selectedUsername
        let pass = newPassword
        let confirm = confirmPassword
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        do {
            let message = try await runner.resetPassword(
                username: user,
                newPassword: pass,
                confirmPassword: confirm
            )
            newPassword = ""
            confirmPassword = ""
            statusMessage = message.isEmpty ? "Password reset for \(user)." : message
        } catch {
            errorMessage = error.description
        }
    }

    @MainActor
    private func performDisableTwoFactor() async {
        let user = selectedUsername
        isBusy = true
        errorMessage = nil
        statusMessage = nil
        defer { isBusy = false }

        do {
            let message = try await runner.disableTwoFactor(username: user)
            statusMessage = message.isEmpty ? "Two-factor authentication turned off for \(user)." : message
            if let index = accounts.firstIndex(where: { $0.username == user }) {
                let existing = accounts[index]
                accounts[index] = ResetAccount(
                    username: existing.username,
                    role: existing.role,
                    hasTwoFactor: false,
                    isDisabled: existing.isDisabled
                )
            }
        } catch {
            errorMessage = error.description
        }
    }
}
