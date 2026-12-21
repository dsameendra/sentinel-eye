// U-28 / AC-808 (base) / M-035:
// App-level DesignSystem tests: GlassSurface metadata & Reduce Transparency fallback,
// live AccessibilityEnvironment updates without relaunch, and static scan forbidding
// `withAnimation` / `NSAnimationContext` outside `MotionPolicy`.
//
// Public Swift API contract expected in mac/SentinelEye/DesignSystem/:
//
//   public struct GlassSurfaceMetadata: Equatable, Sendable {
//       public let name: String
//       public let accessibilityIdentifier: String   // "glass.\(name)"
//       public let opaqueFallback: Bool
//       public let fallbackColor: DesignColor
//       public init(name: String, reduceTransparency: Bool, isDark: Bool)
//   }
//
//   public struct AccessibilitySettings: Equatable, Sendable {
//       public var reduceTransparency: Bool
//       public var reduceMotion: Bool
//       public var increaseContrast: Bool
//       public init(
//           reduceTransparency: Bool = false,
//           reduceMotion: Bool = false,
//           increaseContrast: Bool = false
//       )
//   }
//
//   @MainActor
//   public protocol AccessibilityDisplaySource: AnyObject {
//       var current: AccessibilitySettings { get }
//       var onChange: ((AccessibilitySettings) -> Void)? { get set }
//   }
//
//   @MainActor
//   public final class AccessibilityEnvironment: ObservableObject {
//       @Published public private(set) var reduceTransparency: Bool
//       @Published public private(set) var reduceMotion: Bool
//       @Published public private(set) var increaseContrast: Bool
//       public var settings: AccessibilitySettings { get }
//       public init(source: AccessibilityDisplaySource)
//   }

import Foundation
import SentinelCore
import XCTest

@testable import SentinelEye

@MainActor
private final class FakeAccessibilityDisplaySource: AccessibilityDisplaySource {
    var current: SentinelEye.AccessibilitySettings
    var onChange: ((SentinelEye.AccessibilitySettings) -> Void)?

    init(_ initial: SentinelEye.AccessibilitySettings = SentinelEye.AccessibilitySettings()) {
        self.current = initial
    }

    func emit(_ next: SentinelEye.AccessibilitySettings) {
        current = next
        onChange?(next)
    }
}

final class DesignSystemTests: XCTestCase {
    func testGlassSurfaceIdentifierAndOpaqueFallbackDark() {
        let off = GlassSurfaceMetadata(name: "transport", reduceTransparency: false, isDark: true)
        XCTAssertEqual(off.accessibilityIdentifier, "glass.transport")
        XCTAssertFalse(off.opaqueFallback)

        let on = GlassSurfaceMetadata(name: "transport", reduceTransparency: true, isDark: true)
        XCTAssertEqual(on.accessibilityIdentifier, "glass.transport")
        XCTAssertTrue(on.opaqueFallback)
        XCTAssertEqual(on.fallbackColor, DesignTokens.graphitePanel)
    }

    func testGlassSurfaceOpaqueFallbackLight() {
        let off = GlassSurfaceMetadata(name: "popover", reduceTransparency: false, isDark: false)
        XCTAssertEqual(off.accessibilityIdentifier, "glass.popover")
        XCTAssertFalse(off.opaqueFallback)

        let on = GlassSurfaceMetadata(name: "popover", reduceTransparency: true, isDark: false)
        XCTAssertEqual(on.accessibilityIdentifier, "glass.popover")
        XCTAssertTrue(on.opaqueFallback)
        XCTAssertGreaterThan(
            on.fallbackColor.relativeLuminance,
            0.8,
            "Light Reduce Transparency fallback must be a light system background"
        )
    }

    @MainActor
    func testAccessibilityEnvironmentUpdatesLiveWithoutRelaunch() {
        let source = FakeAccessibilityDisplaySource()
        let env = AccessibilityEnvironment(source: source)

        XCTAssertFalse(env.reduceTransparency)
        XCTAssertFalse(env.reduceMotion)
        XCTAssertFalse(env.increaseContrast)

        source.emit(AccessibilitySettings(reduceTransparency: true, reduceMotion: false, increaseContrast: false))
        XCTAssertTrue(env.reduceTransparency)
        XCTAssertFalse(env.reduceMotion)
        XCTAssertFalse(env.increaseContrast)

        source.emit(AccessibilitySettings(reduceTransparency: true, reduceMotion: true, increaseContrast: false))
        XCTAssertTrue(env.reduceTransparency)
        XCTAssertTrue(env.reduceMotion)
        XCTAssertFalse(env.increaseContrast)

        source.emit(AccessibilitySettings(reduceTransparency: true, reduceMotion: true, increaseContrast: true))
        XCTAssertTrue(env.reduceTransparency)
        XCTAssertTrue(env.reduceMotion)
        XCTAssertTrue(env.increaseContrast)

        source.emit(AccessibilitySettings(reduceTransparency: false, reduceMotion: false, increaseContrast: false))
        XCTAssertFalse(env.reduceTransparency)
        XCTAssertFalse(env.reduceMotion)
        XCTAssertFalse(env.increaseContrast)
    }

    func testNoRawAnimationCallsOutsideMotionPolicy() throws {
        // mac/SentinelEyeTests/DesignSystemTests.swift -> repo root (3 levels up)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SentinelEyeTests
            .deletingLastPathComponent() // mac
            .deletingLastPathComponent() // repo root
        let designSystemDir = repoRoot
            .appendingPathComponent("mac")
            .appendingPathComponent("SentinelEye")
            .appendingPathComponent("DesignSystem")

        let fm = FileManager.default
        guard fm.fileExists(atPath: designSystemDir.path) else {
            XCTFail("Expected DesignSystem directory at \(designSystemDir.path)")
            return
        }

        guard let enumerator = fm.enumerator(at: designSystemDir, includingPropertiesForKeys: nil) else {
            XCTFail("Could not enumerate \(designSystemDir.path)")
            return
        }

        var violations: [String] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            if fileURL.lastPathComponent == "MotionPolicy.swift" {
                continue
            }
            let contents = try String(contentsOf: fileURL, encoding: .utf8)
            for (index, line) in contents.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let text = String(line)
                if text.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    continue
                }
                if text.contains("withAnimation") || text.contains("NSAnimationContext") {
                    violations.append("\(fileURL.lastPathComponent):\(index + 1): \(text)")
                }
            }
        }

        XCTAssertTrue(
            violations.isEmpty,
            "Found raw animation API calls outside MotionPolicy.swift:\n\(violations.joined(separator: "\n"))"
        )
    }
}
