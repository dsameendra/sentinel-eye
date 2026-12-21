// Live accessibility display settings environment (Reduce Transparency, Reduce Motion, Increase Contrast).

import AppKit
import Combine
import Foundation

public struct AccessibilitySettings: Equatable, Sendable {
    public var reduceTransparency: Bool
    public var reduceMotion: Bool
    public var increaseContrast: Bool

    public init(
        reduceTransparency: Bool = false,
        reduceMotion: Bool = false,
        increaseContrast: Bool = false
    ) {
        self.reduceTransparency = reduceTransparency
        self.reduceMotion = reduceMotion
        self.increaseContrast = increaseContrast
    }
}

@MainActor
public protocol AccessibilityDisplaySource: AnyObject {
    var current: AccessibilitySettings { get }
    var onChange: ((AccessibilitySettings) -> Void)? { get set }
}

@MainActor
public final class AccessibilityEnvironment: ObservableObject {
    @Published public private(set) var reduceTransparency: Bool
    @Published public private(set) var reduceMotion: Bool
    @Published public private(set) var increaseContrast: Bool

    public var settings: AccessibilitySettings {
        AccessibilitySettings(
            reduceTransparency: reduceTransparency,
            reduceMotion: reduceMotion,
            increaseContrast: increaseContrast
        )
    }

    private let source: AccessibilityDisplaySource

    public init(source: AccessibilityDisplaySource) {
        self.source = source
        let initial = source.current
        self.reduceTransparency = initial.reduceTransparency
        self.reduceMotion = initial.reduceMotion
        self.increaseContrast = initial.increaseContrast
        self.source.onChange = { [weak self] next in
            self?.apply(next)
        }
    }

    private func apply(_ next: AccessibilitySettings) {
        reduceTransparency = next.reduceTransparency
        reduceMotion = next.reduceMotion
        increaseContrast = next.increaseContrast
    }
}

@MainActor
public final class NSWorkspaceAccessibilitySource: AccessibilityDisplaySource {
    public var current: AccessibilitySettings {
        let workspace = NSWorkspace.shared
        return AccessibilitySettings(
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            reduceMotion: workspace.accessibilityDisplayShouldReduceMotion,
            increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast
        )
    }

    public var onChange: ((AccessibilitySettings) -> Void)?

    private nonisolated(unsafe) var observer: NSObjectProtocol?

    public init() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onChange?(self.current)
            }
        }
    }

    deinit {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }
}
