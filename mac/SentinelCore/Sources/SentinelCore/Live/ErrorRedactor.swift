// Removes what must not be shown from a stream error (AC-323): URL credentials, IP addresses and the recorder's
// host name. When in doubt it removes too much.

import Foundation

public enum ErrorRedactor {
    /// A password may hold a raw space: "scheme://user:" takes everything up to the last "@" of the line.
    private static let spacedUserinfo = pattern(#"(?<=://)[^\r\n/:]*:[^\r\n]*@"#)
    /// Everything up to the last "@" of the token, so a password holding "@", ":" or "/" goes too.
    private static let urlUserinfo = pattern(#"(?<=://)\S*@"#)
    /// "user:pass@host" without a scheme. A "scheme://" is not a user and its password, so the scheme stays.
    private static let bareUserinfo = pattern(#"(?<![^\s"'(=\[])[^\s/:"']+:(?!//)(?:(?!://)[^\s"'])*@"#)
    /// Runs with two or more colons; `inet_pton` decides which of them are addresses.
    private static let ipv6Candidate = pattern(
        #"[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*(?:%[0-9A-Za-z._~-]+)?"#)
    private static let ipv4 = pattern(#"(?<![0-9])(?<![0-9]\.)(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9])(?!\.[0-9])"#)

    public static func redact(_ text: String, recorderHost: String?) -> String {
        // Credentials go both before decoding, which can give a password a "/" where a pattern stops, and after it.
        var result = userinfoRedacted(percentDecoded(userinfoRedacted(text)))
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

    private static func userinfoRedacted(_ text: String) -> String {
        [spacedUserinfo, urlUserinfo, bareUserinfo].reduce(text) { replace($1, in: $0, with: "<credentials>@") }
    }

    /// An encoded credential or address must not hide from the patterns, so "%XX" is decoded first, also when encoded
    /// twice. Control characters, space and quotes stay encoded: decoded, they would cut a credential in two.
    private static func percentDecoded(_ text: String) -> String {
        var result = text
        for _ in 0..<3 where result.contains("%") {
            var bytes: [UInt8] = []
            var rest = result.utf8[...]
            while let byte = rest.popFirst() {
                let digits = rest.prefix(2)
                if byte == UInt8(ascii: "%"), digits.count == 2,
                   digits.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }),
                   let value = UInt8(String(decoding: digits, as: UTF8.self), radix: 16),
                   value > 0x20, value != 0x7F, value != UInt8(ascii: "\""), value != UInt8(ascii: "'") {
                    bytes.append(value)
                    rest = rest.dropFirst(2)
                } else {
                    bytes.append(byte)
                }
            }
            result = String(decoding: bytes, as: UTF8.self)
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
        try! NSRegularExpression(pattern: source, options: .caseInsensitive)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with replacement: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                       withTemplate: replacement)
    }
}
