// macOS 26.0 display-link driver forwarding CADisplayLink ticks to DisplayLinkScheduler (U-39, AC-419).
import AppKit
import Foundation
import QuartzCore
import SentinelCore

@MainActor
public final class DisplayLinkDriver: NSObject {
    @MainActor
    private final class DisplayLinkProxy: NSObject {
        weak var owner: DisplayLinkDriver?

        init(owner: DisplayLinkDriver) {
            self.owner = owner
            super.init()
        }

        @objc func handleDisplayLink(_ sender: CADisplayLink) {
            owner?.handleDisplayLink(sender)
        }
    }

    public let scheduler: DisplayLinkScheduler
    public let registry: PaneStoreRegistry

    private let masterTimeProvider: @MainActor () -> Double
    private let onTick: @MainActor (DisplayLinkTick) -> Void
    private var displayLink: CADisplayLink?
    private var proxy: DisplayLinkProxy?
    private var lastTickTimestamp: CFTimeInterval = 0

    public init(
        scheduler: DisplayLinkScheduler = DisplayLinkScheduler(),
        registry: PaneStoreRegistry,
        masterTimeProvider: @escaping @MainActor () -> Double,
        onTick: @escaping @MainActor (DisplayLinkTick) -> Void
    ) {
        self.scheduler = scheduler
        self.registry = registry
        self.masterTimeProvider = masterTimeProvider
        self.onTick = onTick
        super.init()
    }

    /// Starts driving ticks from the display attached to `view` using `NSView.displayLink(target:selector:)`.
    /// Routes the selector through a weak proxy to avoid a strong retain cycle with `CADisplayLink`.
    public func start(on view: NSView) {
        stop()
        let linkProxy = DisplayLinkProxy(owner: self)
        let link = view.displayLink(target: linkProxy, selector: #selector(DisplayLinkProxy.handleDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: Float(scheduler.refreshHz),
            maximum: Float(scheduler.refreshHz),
            preferred: Float(scheduler.refreshHz)
        )
        link.add(to: .main, forMode: .common)
        proxy = linkProxy
        displayLink = link
        lastTickTimestamp = 0
    }

    public func stop() {
        displayLink?.invalidate()
        displayLink = nil
        proxy?.owner = nil
        proxy = nil
        lastTickTimestamp = 0
    }

    public var isRunning: Bool {
        displayLink != nil
    }

    private func handleDisplayLink(_ sender: CADisplayLink) {
        let now = sender.timestamp
        if lastTickTimestamp > 0 {
            let elapsed = now - lastTickTimestamp
            guard scheduler.shouldTick(elapsedSeconds: elapsed) else { return }
        }
        lastTickTimestamp = now
        let tick = scheduler.tick(masterTime: masterTimeProvider(), registry: registry)
        onTick(tick)
    }
}
