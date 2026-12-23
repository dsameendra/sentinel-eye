// One event, as a card with a thumbnail or as a list row (AC-503, AC-505, F-092, F-094).

import AppKit
import SentinelCore
import SwiftUI

enum EventKindColor {
    static func color(_ kind: String) -> Color {
        switch kind {
        case "motion": Color(designColor: DesignTokens.evMotion)
        case "line", "intrusion": Color(designColor: DesignTokens.evLine)
        case "tamper": Color.sentinelTamperPurple
        case "videoloss": Color(designColor: DesignTokens.evVideoLoss)
        case "bookmark": Color(designColor: DesignTokens.evBookmark)
        default: Color.sentinelTextMuted
        }
    }
}

struct EventCard: View {
    let item: EventItem
    let loader: EventThumbnailLoader
    let mayDelete: Bool
    let offsetMinutes: Int?
    let open: () -> Void
    let delete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            EventThumbnailView(eventID: item.id, loader: loader)
                .overlay(alignment: .topLeading) {
                    EventKindBadge(item: item).padding(6)
                }
                .overlay(alignment: .bottomTrailing) {
                    if !item.row.durationText.isEmpty {
                        StatusPill(item.row.durationText, foreground: .sentinelTextPrimary,
                                   background: .black.opacity(0.65))
                            .padding(6)
                    }
                }
            HStack(alignment: .top, spacing: DesignTokens.Spacing.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.row.cameraName)
                        .font(.system(size: DesignTokens.Typography.small, weight: .semibold))
                        .foregroundStyle(Color.sentinelTextPrimary)
                    Text(item.row.whenText)
                        .font(.system(size: DesignTokens.Typography.label))
                        .monospacedDigit()
                        .foregroundStyle(Color.sentinelTextMuted)
                        .recorderTime(item.event.startUtc, offsetMinutes: offsetMinutes)
                    if let title = item.row.title {
                        Text(title)
                            .font(.system(size: DesignTokens.Typography.label))
                            .foregroundStyle(Color.sentinelTextPrimary)
                    }
                    if let rollOff = item.row.rollOff {
                        EventRollOffTag(rollOff: rollOff)
                    }
                }
                Spacer(minLength: 0)
                EventActionButtons(item: item, mayDelete: mayDelete, open: open, delete: delete)
            }
            .padding(DesignTokens.Spacing.sm)
        }
        .background(Color.sentinelGraphitePanel)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.row.kindLabel), \(item.row.cameraName), \(item.row.whenText)")
        .accessibilityIdentifier("events.card.\(item.id)")
    }
}

struct EventListRow: View {
    let item: EventItem
    let mayDelete: Bool
    let offsetMinutes: Int?
    let open: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            EventKindBadge(item: item)
                .frame(width: 100, alignment: .leading)
            Text(item.row.cameraName)
                .font(.system(size: DesignTokens.Typography.small, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
            Text(item.row.durationText.isEmpty ? item.row.whenText : "\(item.row.whenText) · \(item.row.durationText)")
                .font(.system(size: DesignTokens.Typography.label))
                .monospacedDigit()
                .foregroundStyle(Color.sentinelTextMuted)
                .recorderTime(item.event.startUtc, offsetMinutes: offsetMinutes)
            if let title = item.row.title {
                Text(title)
                    .font(.system(size: DesignTokens.Typography.label))
                    .foregroundStyle(Color.sentinelTextPrimary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let rollOff = item.row.rollOff {
                EventRollOffTag(rollOff: rollOff)
            }
            EventActionButtons(item: item, mayDelete: mayDelete, open: open, delete: delete)
        }
        .padding(DesignTokens.Spacing.sm)
        .background(Color.sentinelGraphitePanel)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.row.kindLabel), \(item.row.cameraName), \(item.row.whenText)")
        .accessibilityIdentifier("events.card.\(item.id)")
    }
}

private struct EventKindBadge: View {
    let item: EventItem

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(EventKindColor.color(item.event.kind))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(item.row.kindLabel)
                .font(.system(size: DesignTokens.Typography.micro, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Capsule().fill(Color.black.opacity(0.65)))
    }
}

private struct EventRollOffTag: View {
    let rollOff: EventRollOff

    var body: some View {
        Text(rollOff.text)
            .font(.system(size: DesignTokens.Typography.micro, weight: .semibold))
            .foregroundStyle(rollOff.isGone ? Color.sentinelLiveRed : Color(designColor: DesignTokens.evMotion))
            .help(rollOff.tooltip)
    }
}

private struct EventActionButtons: View {
    let item: EventItem
    let mayDelete: Bool
    let open: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            if mayDelete {
                Button(action: delete) {
                    Image(systemName: "trash")
                }
                .help("Delete bookmark")
                .accessibilityLabel("Delete bookmark")
                .accessibilityIdentifier("events.delete.\(item.id)")
            }
            let canOpen = item.row.playbackRoute != nil
            Button(action: open) {
                Image(systemName: "clock.arrow.circlepath")
            }
            .disabled(!canOpen)
            .help(canOpen ? "Open in Playback" : EventRow.cameraNotEnabled)
            .accessibilityLabel("Open in Playback")
            .accessibilityValue(canOpen ? "" : EventRow.cameraNotEnabled)
            .accessibilityIdentifier("events.open.\(item.id)")
        }
        .buttonStyle(.borderless)
    }
}

/// A placeholder until the picture arrives, and for good when there is none: a failure says nothing more (AC-503).
private struct EventThumbnailView: View {
    let eventID: Int
    let loader: EventThumbnailLoader
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Color.sentinelVideoTile
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(systemName: failed ? "photo.badge.exclamationmark" : "photo")
                        .font(.system(size: 22))
                        .foregroundStyle(Color.sentinelTextMuted)
                }
            }
            .accessibilityHidden(true)
            .task(id: eventID) {
                switch await loader.load(eventID: eventID) {
                case let .loaded(data):
                    image = NSImage(data: data)
                    failed = image == nil
                case .failed:
                    failed = true
                case .notRequested:
                    break
                }
            }
    }
}
