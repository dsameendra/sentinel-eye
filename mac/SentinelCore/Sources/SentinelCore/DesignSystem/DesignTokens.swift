// DesignSystem tokens and WCAG 2.1 contrast math for Sentinel Eye for macOS.

import Foundation

public struct DesignColor: Equatable, Hashable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double
    public let a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init?(hex: String) {
        let stripped: Substring
        if hex.hasPrefix("#") {
            stripped = hex.dropFirst()
        } else {
            stripped = hex[...]
        }
        guard stripped.count == 6 else {
            return nil
        }
        guard let value = UInt32(stripped, radix: 16) else {
            return nil
        }
        let red = Double((value >> 16) & 0xff) / 255.0
        let green = Double((value >> 8) & 0xff) / 255.0
        let blue = Double(value & 0xff) / 255.0
        self.init(r: red, g: green, b: blue, a: 1.0)
    }

    public var hexString: String {
        func byte(_ c: Double) -> Int {
            let clamped = min(max(c, 0.0), 1.0)
            return Int((clamped * 255.0).rounded())
        }
        return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
    }

    public var relativeLuminance: Double {
        func linearize(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    public func contrastRatio(against other: DesignColor) -> Double {
        let l1 = relativeLuminance
        let l2 = other.relativeLuminance
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

public enum DesignTokens: Sendable {
    private static func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> DesignColor {
        DesignColor(r: Double(r) / 255.0, g: Double(g) / 255.0, b: Double(b) / 255.0, a: 1.0)
    }

    public static let accentBlue = rgb(0x00, 0x74, 0xe8)      // #0074e8
    public static let accentBlueText = rgb(0x2e, 0x97, 0xff)  // #2e97ff
    public static let liveRed = rgb(0xff, 0x45, 0x3a)         // #ff453a
    public static let armedGreen = rgb(0x30, 0xd1, 0x58)      // #30d158
    public static let tamperPurple = rgb(0xbf, 0x5a, 0xf2)    // #bf5af2
    public static let graphiteBg = rgb(0x09, 0x09, 0x0b)      // #09090b
    public static let graphitePanel = rgb(0x18, 0x18, 0x1b)   // #18181b
    public static let graphitePanel2 = rgb(0x22, 0x22, 0x26)  // #222226
    public static let videoTile = rgb(0x06, 0x06, 0x08)       // #060608
    public static let evMotion = rgb(0xff, 0x9f, 0x0a)        // #ff9f0a
    public static let evLine = rgb(0x0a, 0x84, 0xff)          // #0a84ff
    public static let evVideoLoss = rgb(0x8e, 0x8e, 0x93)     // #8e8e93
    public static let evBookmark = rgb(0xe5, 0xe5, 0xea)      // #e5e5ea
    public static let textPrimary = rgb(0xf5, 0xf5, 0xf7)     // #f5f5f7
    public static let textMuted = rgb(0xa1, 0xa1, 0xa6)       // #a1a1a6

    public enum Radius: Sendable {
        public static let xs: Double = 6
        public static let sm: Double = 10
        public static let md: Double = 16
        public static let lg: Double = 22
        public static let xl: Double = 30
        public static let full: Double = 999
    }

    public enum Spacing: Sendable {
        public static let xs: Double = 4
        public static let sm: Double = 8
        public static let md: Double = 14
        public static let lg: Double = 20
        public static let xl: Double = 28
    }

    public enum Typography: Sendable {
        public static let micro: Double = 11
        public static let label: Double = 12
        public static let small: Double = 13
        public static let body: Double = 14
        public static let title: Double = 20
    }

    public struct ColorPair: Equatable, Sendable {
        public let name: String
        public let foreground: DesignColor
        public let background: DesignColor

        public init(name: String, foreground: DesignColor, background: DesignColor) {
            self.name = name
            self.foreground = foreground
            self.background = background
        }
    }

    public static let textPairs: [ColorPair] = [
        ColorPair(name: "textPrimary on graphiteBg", foreground: textPrimary, background: graphiteBg),
        ColorPair(name: "textPrimary on graphitePanel", foreground: textPrimary, background: graphitePanel),
        ColorPair(name: "textPrimary on graphitePanel2", foreground: textPrimary, background: graphitePanel2),
        ColorPair(name: "textMuted on graphiteBg", foreground: textMuted, background: graphiteBg),
        ColorPair(name: "textMuted on graphitePanel", foreground: textMuted, background: graphitePanel),
        ColorPair(name: "textMuted on graphitePanel2", foreground: textMuted, background: graphitePanel2),
        ColorPair(name: "accentBlueText on graphiteBg", foreground: accentBlueText, background: graphiteBg),
        ColorPair(name: "accentBlueText on graphitePanel", foreground: accentBlueText, background: graphitePanel),
        ColorPair(name: "accentBlueText on graphitePanel2", foreground: accentBlueText, background: graphitePanel2),
        ColorPair(name: "white on accentBlue", foreground: rgb(0xff, 0xff, 0xff), background: accentBlue),
    ]

    public static let highContrastTextPairs: [ColorPair] = [
        ColorPair(name: "textPrimary on graphiteBg", foreground: textPrimary, background: graphiteBg),
        ColorPair(name: "textPrimary on graphitePanel", foreground: textPrimary, background: graphitePanel),
        ColorPair(name: "textPrimary on graphitePanel2", foreground: textPrimary, background: graphitePanel2),
        ColorPair(name: "textPrimary on videoTile", foreground: textPrimary, background: videoTile),
        ColorPair(name: "textMuted on graphiteBg", foreground: textMuted, background: graphiteBg),
    ]

    public static let highContrastBorderPairs: [ColorPair] = [
        ColorPair(name: "textMuted border on graphiteBg", foreground: textMuted, background: graphiteBg),
        ColorPair(name: "textMuted border on graphitePanel", foreground: textMuted, background: graphitePanel),
        ColorPair(name: "textMuted border on graphitePanel2", foreground: textMuted, background: graphitePanel2),
        ColorPair(name: "evBookmark border on graphitePanel", foreground: evBookmark, background: graphitePanel),
    ]

    public static let highContrastBorderWidth: Double = 1.5
}
