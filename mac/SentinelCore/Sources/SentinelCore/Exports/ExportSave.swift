// Saving a finished export: the suggested file name and when Show in Finder is offered (AC-514, M-027, M-040).

import Foundation

public enum ExportReveal: Equatable, Sendable {
    case available(URL)
    case unavailable(String)
}

public enum ExportSave {
    public static let saveFirst = "Save it first"
    public static let gone = "The file was moved or deleted"

    /// The server's name from `Content-Disposition`, made safe: it can never leave the folder or hide.
    public static func suggestedFileName(headers: [String: String], jobID: String, package: String?) -> String {
        let value = headers.first { $0.key.lowercased() == "content-disposition" }?.value ?? ""
        return safeName(fileName(inDisposition: value)) ?? fallbackName(jobID: jobID, package: package)
    }

    /// The same before anything is downloaded, for the save panel and a drag: the list names the server's file.
    public static func defaultFileName(for job: ExportJobDTO) -> String {
        safeName(job.download) ?? fallbackName(jobID: job.id, package: job.package)
    }

    private static func fileName(inDisposition value: String) -> String? {
        var plain: String?
        for parameter in value.split(separator: ";") {
            let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            switch pair[0].lowercased() {
            case "filename*":
                if let mark = pair[1].range(of: "''"),
                   let decoded = String(pair[1][mark.upperBound...]).removingPercentEncoding
                {
                    return decoded
                }
            case "filename":
                plain = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            default:
                break
            }
        }
        return plain
    }

    private static func safeName(_ raw: String?) -> String? {
        guard let last = raw?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last else { return nil }
        let printable = String(String.UnicodeScalarView(last.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }))
        // Cut first: the kept end may itself begin with a dot, and that would hide the file.
        let kept = printable.replacingOccurrences(of: ":", with: "-").suffix(200)
        let name = String(kept.drop { $0 == "." || $0 == " " })
        return name.isEmpty ? nil : name
    }

    private static func fallbackName(jobID: String, package: String?) -> String {
        let id = safeName(jobID) ?? "export"
        return "export_\(id).\(package == "plain" ? "mp4" : "zip")"
    }

    /// Only a file the user saved and that is still there; the app's own exports folder is swept and never shown.
    public static func reveal(
        savedFile: URL?, internalExportsDirectory: URL?, fileExists: (URL) -> Bool
    ) -> ExportReveal {
        guard let savedFile else { return .unavailable(saveFirst) }
        if let internalExportsDirectory {
            let inside = internalExportsDirectory.standardizedFileURL.pathComponents.map { $0.lowercased() }
            let path = savedFile.standardizedFileURL.pathComponents.map { $0.lowercased() }
            if path.starts(with: inside) { return .unavailable(saveFirst) }
        }
        return fileExists(savedFile) ? .available(savedFile) : .unavailable(gone)
    }
}
