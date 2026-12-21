// U-28 companion mutation-survivor tests for DesignColor and MotionPolicy.
// Kills survivors DT-07, DT-08, DT-10, MP-07, MP-08.

import Foundation
import Testing

@testable import SentinelCore

@Suite("DesignSystem Mutation Tests")
struct DesignSystemMutationTests {
    @Test("DT-07: hexString clamps out-of-range channels to [0, 1]")
    func hexStringClampsChannels() {
        #expect(DesignColor(r: -0.5, g: 1.5, b: -1.0).hexString.lowercased() == "#00ff00")
        #expect(DesignColor(r: 2.0, g: -0.1, b: 1.25).hexString.lowercased() == "#ff00ff")
    }

    @Test("DT-08: hexString rounds fractional channels instead of truncating")
    func hexStringRoundsFractionalChannels() {
        #expect(DesignColor(r: 0.5, g: 0.5, b: 0.5).hexString.lowercased() == "#808080")
    }

    @Test("DT-10: relativeLuminance uses the 0.04045 sRGB linearization threshold")
    func relativeLuminanceUses04045Threshold() {
        let value = 0.04
        let color = DesignColor(r: value, g: value, b: value)
        let expectedLinear = value / 12.92
        #expect(abs(color.relativeLuminance - expectedLinear) < 1e-6)

        let boundary = 0.04045
        let boundaryColor = DesignColor(r: boundary, g: boundary, b: boundary)
        let expectedBoundaryLinear = boundary / 12.92
        #expect(abs(boundaryColor.relativeLuminance - expectedBoundaryLinear) < 1e-6)
    }

    @Test("MP-07: timelineZoom uses expected duration")
    func timelineZoomDuration() {
        let spec = MotionPolicy.animation(for: .timelineZoom, reduceMotion: false)
        #expect(spec?.duration == 0.16)
        #expect(spec?.curve == "easeOut")
    }

    @Test("MP-08: sheetPresentation uses spring curve")
    func sheetPresentationSpringCurve() {
        let spec = MotionPolicy.animation(for: .sheetPresentation, reduceMotion: false)
        #expect(spec?.curve == "spring")
        #expect(spec?.duration == 0.28)
    }
}
