// The Events filters: cameras, event types, range and the thumbnails switch (AC-501, F-090, L-008). A sidebar in a
// wide window, a sheet in a narrow one (AC-505(4)).

import SentinelCore
import SwiftUI

struct EventsFiltersPanel: View {
    let features: ShellFeatures
    let model: EventsModel
    /// The range control sits in the header while there is room for it.
    let showsRange: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                if showsRange {
                    section("Range") { EventsRangeControl(features: features, model: model) }
                }
                section("Cameras") { cameras }
                section("Event type") { kinds }
                section("View") {
                    Toggle("Show thumbnails", isOn: Binding(
                        get: { model.showThumbnails }, set: { model.setShowThumbnails($0) }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityIdentifier("events.thumbnails")
                }
            }
            .padding(DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(title)
                .font(.system(size: DesignTokens.Typography.micro, weight: .semibold))
                .foregroundStyle(Color.sentinelTextMuted)
            content()
        }
    }

    @ViewBuilder
    private var cameras: some View {
        let selected = model.filter?.selectedCameraIDs ?? []
        ForEach(features.cameras, id: \.id) { camera in
            let isOn = selected.contains(camera.id)
            let isLast = isOn && selected.count == 1
            Toggle(camera.name.isEmpty ? "Camera \(camera.channel)" : camera.name, isOn: Binding(
                get: { isOn }, set: { _ in model.apply { $0.toggleCamera(camera.id) } }
            ))
            .toggleStyle(.checkbox)
            .disabled(isLast)
            .help(isLast ? "At least one camera stays selected" : "")
            .accessibilityIdentifier("events.camera.\(camera.id)")
        }
        if features.cameras.count > 1, selected.count < features.cameras.count {
            Button("Select all") {
                model.apply { $0.selectAllCameras(features.cameras) }
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("events.selectAll")
        }
    }

    private var kinds: some View {
        let selected = model.filter?.kinds ?? Set(EventKindFilter.allCases)
        return ForEach(EventKindFilter.allCases, id: \.self) { kind in
            let isOn = selected.contains(kind)
            let isLast = isOn && selected.count == 1
            Button {
                model.apply { $0.toggleKind(kind) }
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isOn ? EventKindColor.color(kind.rawValue) : Color.sentinelTextMuted)
                    Text(kind.label)
                        .font(.system(size: DesignTokens.Typography.small))
                        .foregroundStyle(isOn ? Color.sentinelTextPrimary : Color.sentinelTextMuted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(isOn ? Color.sentinelGraphitePanel2 : Color.clear))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLast)
            .help(isLast ? "At least one type stays selected" : "")
            .accessibilityAddTraits(isOn ? .isSelected : [])
            .accessibilityIdentifier("events.kind.\(kind.rawValue)")
        }
    }
}

/// Today, 24h, 7d and Custom; nothing searches for a custom range until it is applied.
struct EventsRangeControl: View {
    let features: ShellFeatures
    let model: EventsModel

    @State private var isPickingRange = false
    @State private var from = Date()
    @State private var to = Date()
    @State private var problem: String?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(EventsRangePreset.allCases, id: \.self) { preset in
                let isOn = model.filter?.preset == preset
                Button {
                    if preset == .custom {
                        (from, to) = model.filter?.customRange ?? (from, to)
                        problem = nil
                        isPickingRange = true
                    } else {
                        model.apply { $0.setPreset(preset) }
                    }
                } label: {
                    Text(preset.label)
                        .font(.system(size: DesignTokens.Typography.label, weight: .semibold))
                        .foregroundStyle(isOn ? Color.white : Color.sentinelTextMuted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(isOn ? Color.sentinelAccentBlue : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityIdentifier("events.preset.\(preset)")
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.sentinelGraphitePanel))
        .popover(isPresented: $isPickingRange, arrowEdge: .bottom) { picker }
    }

    @ViewBuilder
    private var picker: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            // The pickers show and take the recorder's clock; without it there is nothing honest to show.
            if let offset = features.recorderOffsetMinutes, let zone = TimeZone(secondsFromGMT: offset * 60) {
                DatePicker("From", selection: $from)
                    .environment(\.timeZone, zone)
                    .accessibilityIdentifier("events.custom.from")
                DatePicker("To", selection: $to)
                    .environment(\.timeZone, zone)
                    .accessibilityIdentifier("events.custom.to")
                if let problem {
                    Text(problem)
                        .font(.system(size: DesignTokens.Typography.label))
                        .foregroundStyle(Color.sentinelLiveRed)
                }
                Button("Show events") {
                    problem = model.applyCustomRange(from: from, to: to)
                    isPickingRange = problem != nil
                }
                .accessibilityIdentifier("events.custom.apply")
            } else {
                Text(TimeFormat.waitingPlaceholder)
            }
        }
        .padding(DesignTokens.Spacing.md)
    }
}
