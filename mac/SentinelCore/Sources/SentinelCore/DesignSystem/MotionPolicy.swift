// Motion policy for Sentinel Eye for macOS. Respects Reduce Motion across all transitions.

import Foundation

public enum MotionTransition: String, CaseIterable, Sendable {
    case pageRotate
    case layoutChange
    case controlAutoHide
    case zoom
    case timelineZoom
    case sheetPresentation
    case toast
    case banner
}

public struct MotionAnimationSpec: Equatable, Sendable {
    public let duration: Double
    public let curve: String

    public init(duration: Double, curve: String) {
        self.duration = duration
        self.curve = curve
    }
}

public enum MotionPolicy: Sendable {
    public static func animation(for transition: MotionTransition, reduceMotion: Bool) -> MotionAnimationSpec? {
        if reduceMotion {
            return nil
        }
        switch transition {
        case .pageRotate:
            return MotionAnimationSpec(duration: 0.25, curve: "easeInOut")
        case .layoutChange:
            return MotionAnimationSpec(duration: 0.22, curve: "easeInOut")
        case .controlAutoHide:
            return MotionAnimationSpec(duration: 0.2, curve: "easeOut")
        case .zoom:
            return MotionAnimationSpec(duration: 0.18, curve: "easeOut")
        case .timelineZoom:
            return MotionAnimationSpec(duration: 0.16, curve: "easeOut")
        case .sheetPresentation:
            return MotionAnimationSpec(duration: 0.28, curve: "spring")
        case .toast:
            return MotionAnimationSpec(duration: 0.2, curve: "easeOut")
        case .banner:
            return MotionAnimationSpec(duration: 0.24, curve: "easeOut")
        }
    }
}
