// The exports tray's state (AC-511, AC-514): polls the job list, announces finished ones, and saves, cancels and
// reveals them.

import AppKit
import Foundation
import Observation
import SentinelCore

@MainActor
@Observable
final class ExportsCenter {
    private(set) var jobs: [ExportJobDTO] = []
    /// Where each job was saved in this session.
    private(set) var savedFiles: [String: URL] = [:]
    private(set) var savingJobIDs: Set<String> = []

    @ObservationIgnored private unowned let context: AppContext
    @ObservationIgnored private unowned let features: ShellFeatures
    @ObservationIgnored private var announcer = ExportAnnouncer()
    @ObservationIgnored private var lastPoll: ContinuousClock.Instant?

    init(context: AppContext, features: ShellFeatures) {
        self.context = context
        self.features = features
    }

    /// Polls until cancelled. Nothing is asked while no window can be seen, and it asks at once when one returns.
    func run() async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let visible = Self.isWindowVisible
            if let interval = ExportTray.pollInterval(jobs, windowVisible: visible), features.mayPoll {
                if lastPoll.map({ clock.now - $0 >= interval }) ?? true { await refresh() }
            } else if !visible {
                lastPoll = nil
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private static var isWindowVisible: Bool {
        !NSApp.isHidden && NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain }
    }

    func refresh() async {
        lastPoll = ContinuousClock().now
        // A blip or a sign-out: the next poll tries again.
        guard let next = try? await context.decode([ExportJobDTO].self, from: .exportsGet), features.exports === self
        else { return }
        jobs = next
        for notice in announcer.update(next) {
            var action: (@MainActor () -> Void)?
            if let id = notice.downloadJobID {
                action = { [weak self] in
                    guard let self, let job = jobs.first(where: { $0.id == id }) else { return }
                    save(job)
                }
            }
            context.router.showToast(notice.message, action: action)
        }
    }

    /// Asks where to put the file, Downloads first, then downloads it there.
    func save(_ job: ExportJobDTO) {
        let panel = NSSavePanel()
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.nameFieldStringValue = ExportSave.defaultFileName(for: job)
        panel.canCreateDirectories = true
        Task {
            guard await panel.begin() == .OK, let url = panel.url else { return }
            do {
                try await write(jobID: job.id, to: url)
            } catch is CancellationError {
                return
            } catch {
                let reason = (error as? APIError)?.detail
                    ?? (error as? VerifiedConnectionError)?.description
                    ?? error.localizedDescription
                context.router.showToast("Couldn't save that export: \(reason)")
            }
        }
    }

    /// Downloads and then reads the file back, so what is on disk is proven to be what arrived.
    func write(jobID: String, to url: URL) async throws {
        savingJobIDs.insert(jobID)
        defer { savingJobIDs.remove(jobID) }
        let download = try await context.downloadExport(jobID: jobID, to: url)
        let digest = download.sha256
        let intact = try await Task.detached { try ExportIntegrity.matches(fileAt: url, sha256: digest) }.value
        guard intact else {
            try? FileManager.default.removeItem(at: url)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "The saved file doesn't match the download."])
        }
        savedFiles[jobID] = url
    }

    func cancel(_ job: ExportJobDTO) async {
        do {
            try await context.send(.exportDelete, pathParameters: ["job_id": job.id])
        } catch let error as APIError {
            context.router.showToast(ExportTray.cancelFailureMessage(error))
        } catch {
            context.router.showToast("Couldn't cancel that export")
        }
        await refresh()
    }

    func revealState(_ job: ExportJobDTO) -> ExportReveal {
        ExportSave.reveal(
            savedFile: savedFiles[job.id],
            internalExportsDirectory: context.internalExportsDirectory,
            fileExists: { FileManager.default.fileExists(atPath: $0.path) }
        )
    }

    func reveal(_ job: ExportJobDTO) {
        switch revealState(job) {
        case let .available(url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case let .unavailable(reason): context.router.showToast(reason)
        }
    }
}
