// Removes what must not be shown from a stream error (AC-323): URL credentials, IP addresses and the recorder's
// host name. When in doubt it removes too much.

import Foundation

public enum ErrorRedactor {
    /// Everything up to the last "@" of the token, so a password holding "@", ":" or "/" goes too.
    private static let urlUserinfo = pattern(#"(?<=://)\S*@"#)
    /// "user:pass@host" without a scheme.
    private static let bareUserinfo = pattern(#"(?<![^\s"'(=\[])[^\s/@:"']+:[^\s/"']*@"#)
    /// Runs with two or more colons; `inet_pton` decides which of them are addresses.
    private static let ipv6Candidate = pattern(
        #"[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*(?:%[0-9A-Za-z._~-]+)?"#)
    private static let ipv4 = pattern(#"(?<![0-9])(?<![0-9]\.)(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9])(?!\.[0-9])"#)

    public static func redact(_ text: String, recorderHost: String?) -> String {
        var result = replace(urlUserinfo, in: text, with: "<credentials>@")
        result = replace(bareUserinfo, in: result, with: "<credentials>@")
        result = redactIPv6(result)
        result = replace(ipv4, in: result, with: "<address>")
        if let recorderHost, !recorderHost.isEmpty {
            // The whole name only: "nvr" is neither "nvram" nor "nvr.lan".
            let host = pattern(#"(?<![A-Za-z0-9_-])(?<![A-Za-z0-9]\.)"#
                + NSRegularExpression.escapedPattern(for: recorderHost)
                + #"(?![A-Za-z0-9_-])(?!\.[A-Za-z0-9])"#)
            result = replace(host, in: result, with: "<recorder>")
        }
        return result
    }

    private static func redactIPv6(_ text: String) -> String {
        var result = text
        // Back to front, so earlier ranges stay valid.
        for match in ipv6Candidate.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let candidate = result[range]
            let zone = candidate.firstIndex(of: "%") ?? candidate.endIndex
            var address = candidate[..<zone]
            // Punctuation around the address is part of the run: "addr:fe80::1", "2001:db8::7:".
            while !isIPv6(address) {
                if let last = address.last, last == ":" || last == ".", !address.hasSuffix("::") {
                    address = address.dropLast()
                } else if address.first == ":", !address.hasPrefix("::") {
                    address = address.dropFirst()
                } else {
                    break
                }
            }
            guard isIPv6(address) else { continue }
            // "std::string" holds the run "d::", which is a valid address.
            let insideWord = address.startIndex > result.startIndex
                && result[result.index(before: address.startIndex)].isLetter
            if insideWord, !address.contains(where: \.isNumber) { continue }
            let end = address.endIndex == zone ? candidate.endIndex : address.endIndex
            result.replaceSubrange(address.startIndex..<end, with: "<address>")
        }
        return result
    }

    private static func isIPv6(_ text: Substring) -> Bool {
        var address = in6_addr()
        return inet_pton(AF_INET6, String(text), &address) == 1
    }

    private static func pattern(_ source: String) -> NSRegularExpression {
        // The patterns are literals apart from an escaped host name, so they always compile.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: source, options: .caseInsensitive)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with replacement: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                       withTemplate: replacement)
    }
}
