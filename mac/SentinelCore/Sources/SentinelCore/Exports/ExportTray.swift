// How the Exports tray behaves (AC-511, F-100..F-102; web/js/exportsTray.js:15-65) and the signing key (AC-512).

import Foundation

public enum ExportJobAction: Equatable, Sendable {
    case download, cancel
}

public enum ExportTray {
    public static func isButtonVisible(_ jobs: [ExportJobDTO]) -> Bool {
        !jobs.isEmpty
    }

    public static func inProgressCount(_ jobs: [ExportJobDTO]) -> Int {
        jobs.count { ExportJobsText.activeStates.contains($0.state) }
    }

    public static func action(for job: ExportJobDTO, now: Date) -> ExportJobAction? {
        switch job.state {
        case "done": (job.expires.map { $0 > now } ?? false) ? .download : nil
        case "queued", "running": .cancel
        default: nil
        }
    }

    public static func isDraggable(_ job: ExportJobDTO, now: Date) -> Bool {
        action(for: job, now: now) == .download
    }

    /// Nil: don't poll while nothing can be seen.
    public static func pollInterval(_ jobs: [ExportJobDTO], windowVisible: Bool) -> Duration? {
        guard windowVisible else { return nil }
        return inProgressCount(jobs) > 0 ? .seconds(2) : .seconds(30)
    }

    public static func cancelFailureMessage(_ error: APIError) -> String {
        error.detail
    }
}

public struct ExportNotice: Equatable, Sendable {
    public let message: String
    public let isFailure: Bool
    /// The job a click downloads.
    public let downloadJobID: String?

    public init(message: String, isFailure: Bool, downloadJobID: String?) {
        self.message = message
        self.isFailure = isFailure
        self.downloadJobID = downloadJobID
    }
}

/// Says when an export seen waiting or running has finished. The first answer only sets the baseline.
public struct ExportAnnouncer: Sendable {
    private var seen: [String: String]?

    public init() {}

    public mutating func update(_ jobs: [ExportJobDTO]) -> [ExportNotice] {
        let previous = seen
        seen = Dictionary(jobs.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        guard let previous else { return [] }
        return jobs.compactMap { job in
            guard let before = previous[job.id], ExportJobsText.activeStates.contains(before) else { return nil }
            let what = ExportJobsText.camerasText(job)
            switch job.state {
            case "done": return ExportNotice(message: "Export ready — \(what)", isFailure: false, downloadJobID: job.id)
            case "error": return ExportNotice(message: "Export failed — \(what)", isFailure: true, downloadJobID: nil)
            default: return nil
            }
        }
    }
}

/// `GET /api/export/signing-key`.
public struct SigningKeyDTO: Decodable, Equatable, Sendable {
    public let publicKeyHex: String
    public let fingerprint: String

    enum CodingKeys: String, CodingKey {
        case publicKeyHex = "public_key_hex"
        case fingerprint
    }
}

public enum SigningKeyText {
    public static let copied = "Copied"

    /// The fingerprint's groups, four to a line.
    public static func lines(_ fingerprint: String) -> [String] {
        let groups = fingerprint.split(separator: " ")
        return stride(from: 0, to: groups.count, by: 4).map {
            groups[$0 ..< min($0 + 4, groups.count)].joined(separator: " ")
        }
    }

    /// The Settings tab that shows the key: Status for an admin, This device for an operator.
    public static func placement(for principal: AppPrincipal) -> SettingsTab? {
        switch principal.role {
        case .admin: .status
        case .operatorRole: .thisDevice
        case .viewer: nil
        }
    }
}
