// The bell in the shell toolbar and its popover (AC-510, F-110).

import SentinelCore
import SwiftUI

struct BellButton: View {
    let router: Router
    let center: BellCenter
    let offsetMinutes: Int?
    @State private var isShowing = false

    var body: some View {
        // The dot is a sibling: inside the button's label it would be merged into the button for VoiceOver.
        ZStack(alignment: .topTrailing) {
            Button {
                isShowing.toggle()
            } label: {
                Label("Notifications", systemImage: "bell")
            }
            .help("Notifications")
            .accessibilityIdentifier("shell.bell")
            .popover(isPresented: $isShowing, arrowEdge: .bottom) {
                BellPopover(center: center, offsetMinutes: offsetMinutes) { route in
                    isShowing = false
                    router.navigate(to: route)
                }
                .task { await center.open() }
            }

            if center.snapshot?.showsDot == true {
                Circle()
                    .fill(Color.sentinelLiveRed)
                    .frame(width: 7, height: 7)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityLabel("Unread events")
                    .accessibilityIdentifier("bell.dot")
            }
        }
    }
}

private struct BellPopover: View {
    let center: BellCenter
    let offsetMinutes: Int?
    let open: (AppRoute) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack {
                Text("Notifications")
                    .font(.system(size: DesignTokens.Typography.small, weight: .semibold))
                    .foregroundStyle(Color.sentinelTextPrimary)
                Spacer()
                if let offsetMinutes {
                    RecorderZoneTag(instant: Date(), offsetMinutes: offsetMinutes)
                }
            }

            if let message = center.snapshot?.errorMessage {
                note(message, identifier: "bell.error")
            } else if let items = center.snapshot?.items, !items.isEmpty {
                ForEach(items) { item in
                    Button {
                        if let route = item.route { open(route) }
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.system(size: DesignTokens.Typography.small, weight: .medium))
                                .foregroundStyle(Color.sentinelTextPrimary)
                            Text(item.ago)
                                .font(.system(size: DesignTokens.Typography.micro))
                                .foregroundStyle(Color.sentinelTextMuted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(item.route == nil)
                    .recorderTime(item.startUtc, offsetMinutes: offsetMinutes)
                    .accessibilityIdentifier("bell.item.\(item.id)")
                }
            } else {
                note(BellText.empty, identifier: "bell.empty")
            }

            Divider()
            Button(BellText.seeAll) { open(.events) }
                .buttonStyle(.link)
                .accessibilityIdentifier("bell.seeAll")
        }
        .padding(DesignTokens.Spacing.md)
        .frame(width: 300)
        .background(Color.sentinelGraphitePanel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bell.popover")
    }

    private func note(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(.system(size: DesignTokens.Typography.small))
            .foregroundStyle(Color.sentinelTextMuted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .accessibilityIdentifier(identifier)
    }
}
