import Foundation

/// Structured error mapped from non-2xx HTTP responses or decoding failures.
public enum APIError: Error, Equatable, Sendable {
    case unauthorized(code: String?, detail: String)
    case forbidden(code: String?, detail: String)
    case notFound(detail: String)
    case rateLimited(retryAfter: Int?, detail: String)
    case clockUnknown(detail: String)
    case serviceUnavailable(detail: String)
    case serverError(status: Int, detail: String)
    case httpError(status: Int, code: String?, detail: String)
    case decodingError(String)

    public var status: Int? {
        switch self {
        case .unauthorized:
            return 401
        case .forbidden:
            return 403
        case .notFound:
            return 404
        case .rateLimited:
            return 429
        case .clockUnknown, .serviceUnavailable:
            return 503
        case let .serverError(status, _):
            return status
        case let .httpError(status, _, _):
            return status
        case .decodingError:
            return nil
        }
    }

    public var code: String? {
        switch self {
        case let .unauthorized(code, _):
            return code
        case let .forbidden(code, _):
            return code
        case .rateLimited:
            return "rate_limited"
        case let .httpError(_, code, _):
            return code
        case .notFound, .clockUnknown, .serviceUnavailable, .serverError, .decodingError:
            return nil
        }
    }

    public var detail: String {
        switch self {
        case let .unauthorized(_, detail),
             let .forbidden(_, detail),
             let .notFound(detail),
             let .rateLimited(_, detail),
             let .clockUnknown(detail),
             let .serviceUnavailable(detail),
             let .serverError(_, detail),
             let .httpError(_, _, detail),
             let .decodingError(detail):
            return detail
        }
    }

    public var retryAfter: Int? {
        switch self {
        case let .rateLimited(retryAfter, _):
            return retryAfter
        default:
            return nil
        }
    }

    public var requiresSignIn: Bool {
        if case .unauthorized = self {
            return true
        }
        return false
    }

    public var requiresTwoFactorEnrolment: Bool {
        if case let .forbidden(code, _) = self {
            return code == "2fa_required"
        }
        return false
    }

    /// Maps an HTTP response into a typed ``APIError``.
    public static func from(response: LoopbackHTTPResponse) -> APIError {
        let parsed = parseBody(response.body, status: response.status)
        let retryAfter = parseRetryAfter(from: response.headers)

        switch response.status {
        case 401:
            return .unauthorized(code: parsed.code, detail: parsed.detail)
        case 403:
            return .forbidden(code: parsed.code, detail: parsed.detail)
        case 404:
            return .notFound(detail: parsed.detail)
        case 429:
            return .rateLimited(retryAfter: retryAfter, detail: parsed.detail)
        case 503:
            if isClockUnknown(code: parsed.code, detail: parsed.detail) {
                return .clockUnknown(detail: parsed.detail)
            }
            return .serviceUnavailable(detail: parsed.detail)
        case 500 ... 599:
            return .serverError(status: response.status, detail: parsed.detail)
        default:
            return .httpError(status: response.status, code: parsed.code, detail: parsed.detail)
        }
    }

    private static func isClockUnknown(code: String?, detail: String) -> Bool {
        if code?.uppercased() == "TZ_UNKNOWN" {
            return true
        }
        let upper = detail.uppercased()
        if upper.contains("TZ_UNKNOWN") {
            return true
        }
        let lower = detail.lowercased()
        return lower.contains("recorder's clock") || lower.contains("clock isn't known")
    }

    private static func parseRetryAfter(from headers: [String: String]) -> Int? {
        // Sorted so a duplicate differently-cased header resolves deterministically.
        for key in headers.keys.sorted() where key.lowercased() == "retry-after" {
            let trimmed = (headers[key] ?? "").trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 10,
                  trimmed.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let seconds = Int(trimmed) else { continue }
            return min(seconds, 3600)
        }
        return nil
    }

    static let maxTextLength = 512

    static func capped(_ text: String) -> String {
        text.count <= maxTextLength ? text : String(text.prefix(maxTextLength))
    }

    private static func parseBody(_ data: Data, status: Int) -> (code: String?, detail: String) {
        if !data.isEmpty,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            let code = (obj["code"] as? String).map(capped)
            if let detailString = obj["detail"] as? String {
                return (code, capped(detailString))
            }
            if let detailArray = obj["detail"] as? [[String: Any]] {
                let formatted = formatValidationErrors(detailArray)
                if !formatted.isEmpty {
                    return (code, capped(formatted))
                }
            }
            if let message = obj["message"] as? String {
                return (code, capped(message))
            }
            if let errorText = obj["error"] as? String {
                return (code, capped(errorText))
            }
        }

        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            return (nil, capped(text))
        }
        return (nil, "HTTP \(status)")
    }

    private static func formatValidationErrors(_ items: [[String: Any]]) -> String {
        items.compactMap { item in
            guard let msg = item["msg"] as? String else { return nil }
            let loc = (item["loc"] as? [Any]) ?? []
            if let last = loc.last {
                let field = String(describing: last)
                if !field.isEmpty {
                    return "\(capped(field)): \(capped(msg))"
                }
            }
            return capped(msg)
        }.joined(separator: "; ")
    }
}
