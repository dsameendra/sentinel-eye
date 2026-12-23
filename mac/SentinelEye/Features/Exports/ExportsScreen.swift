// The Exports popover (AC-511, F-100).

import SentinelCore
import SwiftUI

struct ExportsScreen: View {
    let context: AppContext

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack {
                Text("Exports")
                    .font(.system(size: DesignTokens.Typography.body, weight: .semibold))
                    .foregroundStyle(Color.sentinelTextPrimary)
                Spacer()
                if let offset = context.features.recorderOffsetMinutes {
                    RecorderZoneTag(instant: Date(), offsetMinutes: offset)
                }
            }

            if let center = context.features.exports, !center.jobs.isEmpty {
                ScrollView {
                    VStack(spacing: DesignTokens.Spacing.sm) {
                        ForEach(ExportJobsText.sorted(center.jobs)) { job in
                            ExportRow(job: job, center: center, offsetMinutes: context.features.recorderOffsetMinutes)
                        }
                    }
                }
            } else {
                Text(ExportJobsText.empty)
                    .font(.system(size: DesignTokens.Typography.small))
                    .foregroundStyle(Color.sentinelTextMuted)
                    .accessibilityIdentifier("exports.empty")
                Spacer(minLength: 0)
            }

            Text(ExportJobsText.footer)
                .font(.system(size: DesignTokens.Typography.micro))
                .foregroundStyle(Color.sentinelTextMuted)
                .accessibilityIdentifier("exports.footer")
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.sentinelGraphitePanel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen.exports")
        .task { await context.features.exports?.refresh() }
    }
}

private struct ExportRow: View {
    let job: ExportJobDTO
    let center: ExportsCenter
    let offsetMinutes: Int?

    var body: some View {
        let now = Date()
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            details(now: now)
                .overlay {
                    if ExportTray.isDraggable(job, now: now) {
                        ExportDragSource(fileName: ExportSave.defaultFileName(for: job)) { [center, id = job.id] url in
                            try await center.write(jobID: id, to: url)
                        }
                    }
                }
            actions(now: now)
        }
        .padding(DesignTokens.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                .fill(Color.sentinelGraphitePanel2)
        )
        .contextMenu {
            if job.state == "done" {
                Button("Show in Finder") { center.reveal(job) }
                    .disabled(revealURL == nil)
                if ExportTray.action(for: job, now: now) == .download {
                    Button("Download") { center.save(job) }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("exports.row.\(job.id)")
    }

    private func details(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ExportJobsText.camerasText(job))
                .font(.system(size: DesignTokens.Typography.small, weight: .semibold))
                .foregroundStyle(Color.sentinelTextPrimary)
            Text(rangeLine)
                .font(.system(size: DesignTokens.Typography.micro))
                .monospacedDigit()
                .foregroundStyle(Color.sentinelTextMuted)
                .recorderTime(job.startUtc, offsetMinutes: offsetMinutes)
            Text(ExportJobsText.statusText(job, now: now))
                .font(.system(size: DesignTokens.Typography.micro))
                .foregroundStyle(job.state == "error" || job.state == "interrupted"
                    ? Color.sentinelLiveRed : Color.sentinelTextMuted)
                .fixedSize(horizontal: false, vertical: true)
            if job.state == "running" {
                ProgressView(value: min(100, max(0, job.percent ?? 0)), total: 100)
                    .accessibilityLabel("Export progress")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rangeLine: String {
        let range = ExportJobsText.rangeText(job, offsetMinutes: offsetMinutes)
        guard let name = job.operatorName, !name.isEmpty else { return range }
        return "\(range) · \(name)"
    }

    private var revealURL: URL? {
        if case let .available(url) = center.revealState(job) { return url }
        return nil
    }

    private func actions(now: Date) -> some View {
        VStack(alignment: .trailing, spacing: DesignTokens.Spacing.xs) {
            switch ExportTray.action(for: job, now: now) {
            case .download:
                Button("Download") { center.save(job) }
                    .disabled(center.savingJobIDs.contains(job.id))
                    .accessibilityIdentifier("exports.download.\(job.id)")
            case .cancel:
                Button("Cancel") {
                    Task { await center.cancel(job) }
                }
                .accessibilityIdentifier("exports.cancel.\(job.id)")
            case nil:
                EmptyView()
            }
            if job.state == "done" {
                Button("Show in Finder") { center.reveal(job) }
                    .disabled(revealURL == nil)
                    .help(revealHelp)
                    .accessibilityIdentifier("exports.reveal.\(job.id)")
            }
        }
        .controlSize(.small)
    }

    private var revealHelp: String {
        if case let .unavailable(reason) = center.revealState(job) { return reason }
        return "Show in Finder"
    }
}
