// The fingerprint of the key that signs exported evidence, with Copy (AC-512, F-103).

import AppKit
import SentinelCore
import SwiftUI

struct SigningKeyView: View {
    let context: AppContext
    @State private var fingerprint: String?
    @State private var copied = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text("Export signing key")
                .font(.system(size: DesignTokens.Typography.body, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
            if let fingerprint {
                Text(SigningKeyText.lines(fingerprint).joined(separator: "\n"))
                    .font(.system(size: DesignTokens.Typography.small, design: .monospaced))
                    .foregroundStyle(Color.sentinelTextPrimary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("signingKey.fingerprint")
                Button(copied ? SigningKeyText.copied : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(fingerprint, forType: .string)
                    copied = true
                }
                .accessibilityIdentifier("signingKey.copy")
            } else {
                Text(failure ?? "Loading…")
                    .font(.system(size: DesignTokens.Typography.small))
                    .foregroundStyle(Color.sentinelTextMuted)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("signingKey")
        .task {
            do {
                fingerprint = try await context.decode(SigningKeyDTO.self, from: .exportSigningKey).fingerprint
            } catch {
                failure = (error as? APIError)?.detail ?? "Couldn't read the signing key"
            }
        }
    }
}
