// U-28 / AC-220 / AC-808 (base) / M-035:
// Swift DesignSystem core tests: color tokens, radii, spacing, typography, WCAG contrast math,
// Increase Contrast thresholds, and MotionPolicy.
//
// Public Swift API contract expected in SentinelCore/DesignSystem/:
//
//   public struct DesignColor: Equatable, Hashable, Sendable {
//       public let r: Double
//       public let g: Double
//       public let b: Double
//       public let a: Double
//       public init(r: Double, g: Double, b: Double, a: Double = 1.0)
//       public init?(hex: String)
//       public var hexString: String { get }
//       public var relativeLuminance: Double { get }
//       public func contrastRatio(against other: DesignColor) -> Double
//   }
//
//   public enum DesignTokens: Sendable {
//       public static let accentBlue: DesignColor       // #0074e8
//       public static let accentBlueText: DesignColor   // #2e97ff
//       public static let liveRed: DesignColor          // #ff453a
//       public static let armedGreen: DesignColor       // #30d158
//       public static let tamperPurple: DesignColor     // #bf5af2
//       public static let graphiteBg: DesignColor       // #09090b
//       public static let graphitePanel: DesignColor    // #18181b
//       public static let graphitePanel2: DesignColor   // #222226
//       public static let videoTile: DesignColor        // #060608
//       public static let evMotion: DesignColor         // #ff9f0a
//       public static let evLine: DesignColor           // #0a84ff
//       public static let evVideoLoss: DesignColor      // #8e8e93
//       public static let evBookmark: DesignColor       // #e5e5ea
//       public static let textPrimary: DesignColor      // #f5f5f7
//       public static let textMuted: DesignColor        // #a1a1a6
//
//       public enum Radius: Sendable {
//           public static let xs: Double     // 6
//           public static let sm: Double     // 10
//           public static let md: Double     // 16
//           public static let lg: Double     // 22
//           public static let xl: Double     // 30
//           public static let full: Double   // 999
//       }
//
//       public enum Spacing: Sendable {
//           public static let xs: Double     // 4
//           public static let sm: Double     // 8
//           public static let md: Double     // 14
//           public static let lg: Double     // 20
//           public static let xl: Double     // 28
//       }
//
//       public enum Typography: Sendable {
//           public static let micro: Double  // 11
//           public static let label: Double  // 12
//           public static let small: Double  // 13
//           public static let body: Double   // 14
//           public static let title: Double  // 20
//       }
//
//       public struct ColorPair: Equatable, Sendable {
//           public let name: String
//           public let foreground: DesignColor
//           public let background: DesignColor
//           public init(name: String, foreground: DesignColor, background: DesignColor)
//       }
//
//       public static let textPairs: [ColorPair]
//       public static let highContrastTextPairs: [ColorPair]
//       public static let highContrastBorderPairs: [ColorPair]
//       public static let highContrastBorderWidth: Double // 1.5
//   }
//
//   public enum MotionTransition: String, CaseIterable, Sendable {
//       case pageRotate
//       case layoutChange
//       case controlAutoHide
//       case zoom
//       case timelineZoom
//       case sheetPresentation
//       case toast
//       case banner
//   }
//
//   public struct MotionAnimationSpec: Equatable, Sendable {
//       public let duration: Double
//       public let curve: String
//       public init(duration: Double, curve: String)
//   }
//
//   public enum MotionPolicy: Sendable {
//       public static func animation(for transition: MotionTransition, reduceMotion: Bool) -> MotionAnimationSpec?
//   }

import Foundation
import Testing

@testable import SentinelCore

private func referenceLuminance(r: Double, g: Double, b: Double) -> Double {
    func linearize(_ c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
}

private func referenceContrast(_ fg: DesignColor, _ bg: DesignColor) -> Double {
    let l1 = referenceLuminance(r: fg.r, g: fg.g, b: fg.b)
    let l2 = referenceLuminance(r: bg.r, g: bg.g, b: bg.b)
    let lighter = max(l1, l2)
    let darker = min(l1, l2)
    return (lighter + 0.05) / (darker + 0.05)
}

@Suite("DesignSystem Core Tokens")
struct DesignSystemTokenTests {
    @Test("All required hex color tokens match docs/DESIGN.md")
    func colorTokensMatchSpec() {
        let expected: [(String, DesignColor, String)] = [
            ("accentBlue", DesignTokens.accentBlue, "#0074e8"),
            ("accentBlueText", DesignTokens.accentBlueText, "#2e97ff"),
            ("liveRed", DesignTokens.liveRed, "#ff453a"),
            ("armedGreen", DesignTokens.armedGreen, "#30d158"),
            ("tamperPurple", DesignTokens.tamperPurple, "#bf5af2"),
            ("graphiteBg", DesignTokens.graphiteBg, "#09090b"),
            ("graphitePanel", DesignTokens.graphitePanel, "#18181b"),
            ("graphitePanel2", DesignTokens.graphitePanel2, "#222226"),
            ("videoTile", DesignTokens.videoTile, "#060608"),
            ("evMotion", DesignTokens.evMotion, "#ff9f0a"),
            ("evLine", DesignTokens.evLine, "#0a84ff"),
            ("evVideoLoss", DesignTokens.evVideoLoss, "#8e8e93"),
            ("evBookmark", DesignTokens.evBookmark, "#e5e5ea"),
            ("textPrimary", DesignTokens.textPrimary, "#f5f5f7"),
            ("textMuted", DesignTokens.textMuted, "#a1a1a6"),
        ]
        for (name, color, hex) in expected {
            #expect(color.hexString.lowercased() == hex, "\(name) expected \(hex), got \(color.hexString)")
            #expect(DesignColor(hex: hex) == color, "\(name) round-trip from hex \(hex) failed")
        }
    }

    @Test("Invalid hex strings return nil")
    func invalidHexReturnsNil() {
        #expect(DesignColor(hex: "") == nil)
        #expect(DesignColor(hex: "#12345") == nil)
        #expect(DesignColor(hex: "zzzzzz") == nil)
        #expect(DesignColor(hex: "#1234567") == nil)
    }

    @Test("Radius tokens match docs/DESIGN.md (6/10/16/22/30/999)")
    func radiusTokensMatchSpec() {
        #expect(DesignTokens.Radius.xs == 6)
        #expect(DesignTokens.Radius.sm == 10)
        #expect(DesignTokens.Radius.md == 16)
        #expect(DesignTokens.Radius.lg == 22)
        #expect(DesignTokens.Radius.xl == 30)
        #expect(DesignTokens.Radius.full == 999)
    }

    @Test("Spacing tokens match docs/DESIGN.md (4/8/14/20/28)")
    func spacingTokensMatchSpec() {
        #expect(DesignTokens.Spacing.xs == 4)
        #expect(DesignTokens.Spacing.sm == 8)
        #expect(DesignTokens.Spacing.md == 14)
        #expect(DesignTokens.Spacing.lg == 20)
        #expect(DesignTokens.Spacing.xl == 28)
    }

    @Test("Typography tokens match docs/DESIGN.md (11/12/13/14/20)")
    func typographyTokensMatchSpec() {
        #expect(DesignTokens.Typography.micro == 11)
        #expect(DesignTokens.Typography.label == 12)
        #expect(DesignTokens.Typography.small == 13)
        #expect(DesignTokens.Typography.body == 14)
        #expect(DesignTokens.Typography.title == 20)
    }
}

@Suite("DesignSystem WCAG Contrast")
struct DesignSystemContrastTests {
    @Test("Relative luminance matches WCAG reference formula")
    func luminanceMatchesReference() {
        let black = DesignColor(r: 0, g: 0, b: 0)
        let white = DesignColor(r: 1, g: 1, b: 1)
        #expect(abs(black.relativeLuminance - 0.0) < 1e-9)
        #expect(abs(white.relativeLuminance - 1.0) < 1e-9)
        #expect(abs(black.contrastRatio(against: white) - 21.0) < 1e-6)
        #expect(abs(white.contrastRatio(against: black) - 21.0) < 1e-6)

        let mid = DesignTokens.accentBlueText
        let expected = referenceLuminance(r: mid.r, g: mid.g, b: mid.b)
        #expect(abs(mid.relativeLuminance - expected) < 1e-6)
    }

    @Test("Normal text/background token pairs clear WCAG AA 4.5:1")
    func normalTextPairsClearAA() {
        #expect(!DesignTokens.textPairs.isEmpty)
        for pair in DesignTokens.textPairs {
            let ratio = pair.foreground.contrastRatio(against: pair.background)
            let ref = referenceContrast(pair.foreground, pair.background)
            #expect(abs(ratio - ref) < 1e-6, "\(pair.name): contrastRatio mismatch")
            #expect(ratio >= 4.5, "\(pair.name): ratio \(ratio) < 4.5")
        }
    }

    @Test("Increase Contrast text/background token pairs clear WCAG AAA 7.0:1")
    func highContrastTextPairsClearAAA() {
        #expect(!DesignTokens.highContrastTextPairs.isEmpty)
        for pair in DesignTokens.highContrastTextPairs {
            let ratio = pair.foreground.contrastRatio(against: pair.background)
            let ref = referenceContrast(pair.foreground, pair.background)
            #expect(abs(ratio - ref) < 1e-6, "\(pair.name): contrastRatio mismatch")
            #expect(ratio >= 7.0, "\(pair.name): ratio \(ratio) < 7.0")
        }
    }

    @Test("Increase Contrast borders clear 3.0:1 with width 1.5 pt")
    func highContrastBordersClear3To1() {
        #expect(DesignTokens.highContrastBorderWidth == 1.5)
        #expect(!DesignTokens.highContrastBorderPairs.isEmpty)
        for pair in DesignTokens.highContrastBorderPairs {
            let ratio = pair.foreground.contrastRatio(against: pair.background)
            let ref = referenceContrast(pair.foreground, pair.background)
            #expect(abs(ratio - ref) < 1e-6, "\(pair.name): contrastRatio mismatch")
            #expect(ratio >= 3.0, "\(pair.name): border ratio \(ratio) < 3.0")
        }
    }
}

@Suite("DesignSystem MotionPolicy")
struct DesignSystemMotionPolicyTests {
    @Test("All required transition IDs exist")
    func allTransitionIDsPresent() {
        let required: Set<MotionTransition> = [
            .pageRotate,
            .layoutChange,
            .controlAutoHide,
            .zoom,
            .timelineZoom,
            .sheetPresentation,
            .toast,
            .banner,
        ]
        #expect(Set(MotionTransition.allCases) == required)
    }

    @Test("Reduce Motion returns nil for every transition ID")
    func reduceMotionDisablesAllTransitions() {
        for id in MotionTransition.allCases {
            #expect(
                MotionPolicy.animation(for: id, reduceMotion: true) == nil,
                "Expected nil for \(id.rawValue) when reduceMotion == true"
            )
        }
    }

    @Test("Normal motion returns a positive-duration spec for every transition ID")
    func normalMotionEnablesAllTransitions() {
        for id in MotionTransition.allCases {
            let spec = MotionPolicy.animation(for: id, reduceMotion: false)
            #expect(spec != nil, "Expected non-nil for \(id.rawValue) when reduceMotion == false")
            if let spec {
                #expect(spec.duration > 0, "Expected positive duration for \(id.rawValue)")
                #expect(!spec.curve.isEmpty, "Expected non-empty curve for \(id.rawValue)")
            }
        }
    }
}
