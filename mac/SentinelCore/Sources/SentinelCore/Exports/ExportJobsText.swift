// Export jobs as `GET /api/export` sends them, their wording and their order (AC-511, F-100; web/js/exportjobs.js,
// with the vectors of tools/test_exportjobs.mjs).

import Foundation

public struct ExportJobDTO: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let state: String
    public let cameras: [String]?
    public let startUtc: String?
    public let endUtc: String?
    public let package: String?
    public let operatorName: String?
    public let position: Int?
    public let percent: Double?
    public let progress: String?
    public let error: String?
    public let sizeBytes: Int?
    public let createdUtc: String?
    public let expiresUtc: String?
    /// The server's file, relative to its exports folder. Only the last part is ever used, as a suggested name.
    public let download: String?

    enum CodingKeys: String, CodingKey {
        case id, state, cameras, package, position, percent, progress, error, download
        case startUtc = "start_utc"
        case endUtc = "end_utc"
        case operatorName = "operator"
        case sizeBytes = "size_bytes"
        case createdUtc = "created_utc"
        case expiresUtc = "expires_utc"
    }

    var expires: Date? { expiresUtc.flatMap(TimeFormat.parseISO8601) }
}

public enum ExportJobsText {
    public static let activeStates: Set<String> = ["queued", "running", "cancelling"]
    public static let footer = "Exports run one at a time and are kept for 2 hours."
    public static let empty = "No exports yet. Make one from Playback."

    public static func camerasText(_ job: ExportJobDTO) -> String {
        let names = job.cameras ?? []
        if names.isEmpty { return "Export" }
        if names.count <= 2 { return names.joined(separator: ", ") }
        return "\(names[0]), \(names[1]) +\(names.count - 2)"
    }

    /// "14 Nov 21:05:10 – 21:07:40" in the recorder's clock; waits while the offset is unknown.
    public static func rangeText(_ job: ExportJobDTO, offsetMinutes: Int?) -> String {
        guard let start = job.startUtc.flatMap(TimeFormat.parseISO8601),
              let end = job.endUtc.flatMap(TimeFormat.parseISO8601)
        else { return "" }
        guard let offset = offsetMinutes, TimeFormat.isValidOffset(minutes: offset) else {
            return TimeFormat.waitingPlaceholder
        }
        let a = TimeFormat.parts(fromEpoch: start.timeIntervalSince1970, offsetMinutes: offset)
        let b = TimeFormat.parts(fromEpoch: end.timeIntervalSince1970, offsetMinutes: offset)
        let day = { (p: RecorderDateParts) in "\(p.day) \(EventWhen.monthName(p.month))" }
        let time = { (p: RecorderDateParts) in String(format: "%02d:%02d:%02d", p.hour, p.minute, p.second) }
        let sameDay = a.year == b.year && a.month == b.month && a.day == b.day
        return "\(day(a)) \(time(a)) – \(sameDay ? "" : day(b) + " ")\(time(b))"
    }

    public static func sizeText(_ bytes: Int?) -> String {
        guard let bytes, bytes > 0 else { return "" }
        let size = Double(bytes)
        if bytes < 1 << 20 { return "\(max(1, Int((size / 1024).rounded()))) KB" }
        if bytes < 1 << 30 {
            return String(format: bytes < 10 << 20 ? "%.1f MB" : "%.0f MB", size / Double(1 << 20))
        }
        return String(format: "%.1f GB", size / Double(1 << 30))
    }

    /// One line saying where the job is.
    public static func statusText(_ job: ExportJobDTO, now: Date) -> String {
        switch job.state {
        case "queued":
            let position = job.position ?? 0
            return position > 1 ? "Waiting — \(position - 1) ahead of it" : "Waiting — next in line"
        case "running":
            let percent = job.percent.map { "\(Int($0.rounded()))% · " } ?? ""
            return percent + (nonEmpty(job.progress) ?? "Exporting")
        case "cancelling":
            return "Cancelling…"
        case "cancelled":
            return "Cancelled"
        case "error", "interrupted":
            return nonEmpty(job.error) ?? "Failed"
        case "done":
            var line = job.package == "signed" ? "Signed package" : "Clip"
            let size = sizeText(job.sizeBytes)
            if !size.isEmpty { line += " · \(size)" }
            guard let left = job.expires?.timeIntervalSince(now) else { return line }
            if left <= 0 { return line + " · expired" }
            if left < 3600 { return line + " · kept \(max(1, Int((left / 60).rounded()))) min more" }
            return line + " · kept \(Int((left / 3600).rounded())) h more"
        default:
            return job.state
        }
    }

    /// What is running, then the queue in the order it will run, then finished jobs newest first.
    public static func sorted(_ jobs: [ExportJobDTO]) -> [ExportJobDTO] {
        func rank(_ job: ExportJobDTO) -> Int {
            switch job.state {
            case "running", "cancelling": 0
            case "queued": 1
            default: 2
            }
        }
        func made(_ job: ExportJobDTO) -> Date {
            job.createdUtc.flatMap(TimeFormat.parseISO8601) ?? .distantPast
        }
        return jobs.sorted { a, b in
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            if rank(a) == 1 { return (a.position ?? 0) < (b.position ?? 0) }
            return made(a) > made(b)
        }
    }

    private static func nonEmpty(_ text: String?) -> String? {
        text.flatMap { $0.isEmpty ? nil : $0 }
    }
}
