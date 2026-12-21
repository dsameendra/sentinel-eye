import Foundation

/// Byte-wise constant-time comparison helpers for security-sensitive values.
public enum ConstantTime: Sendable {
    /// Returns `true` if `a` and `b` have the same length and identical bytes
    /// without short-circuiting on byte or length mismatches.
    public static func equal(_ a: Data, _ b: Data) -> Bool {
        let aBytes = Array(a)
        let bBytes = Array(b)
        let maxLen = max(aBytes.count, bBytes.count)
        var diff: UInt8 = 0
        for i in 0..<maxLen {
            let x: UInt8 = i < aBytes.count ? aBytes[i] : 0
            let y: UInt8 = i < bBytes.count ? bBytes[i] : 0
            diff |= x ^ y
        }
        let lengthDiff = aBytes.count ^ bBytes.count
        return diff == 0 && lengthDiff == 0
    }

    /// Returns `true` if the UTF-8 byte representations of `a` and `b` are equal
    /// in constant time.
    public static func equal(_ a: String, _ b: String) -> Bool {
        equal(Data(a.utf8), Data(b.utf8))
    }
}
