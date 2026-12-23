// One live tile: stream, decoder, status machine and veil joined together (AC-304, AC-305, AC-323, F-164..F-166),
// and the SwiftUI view that shows it. Samples are decoded on the stream's thread; only UI state reaches the main actor.

import AppKit
import AVFoundation
import Observation
import SentinelCore
import SwiftUI

// MARK: - Stream

@MainActor
protocol TileStream: AnyObject {
    var lastError: String? { get }
    /// Nothing will bring it back, so the tile must not restart it.
    var isTerminal: Bool { get }
    /// It is restarting itself, so the tile must not restart it too.
    var isReconnecting: Bool { get }
    func start()
    func stop()
}

extension LiveStream: TileStream {
    var isTerminal: Bool {
        switch state {
        case .authRequired, .forbidden, .failed: true
        default: false
        }
    }

    var isReconnecting: Bool {
        if case .reconnecting = state { true } else { false }
    }
}

typealias TileStreamMaker = @MainActor (
    _ quality: TileQuality,
    _ onConfig: @escaping @Sendable (FMP4Config) -> Void,
    _ onSample: @escaping @Sendable (FMP4Sample) -> Void
) -> any TileStream

// MARK: - Screen

/// Where a stream's pictures go.
protocol TileSink: Sendable {
    func show(_ picture: DecodedPicture)
}

/// The layer a tile draws on. Pictures are enqueued from decoder threads, so 16 tiles do not draw through the UI thread.
final class TileScreen: TileSink, @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let lock = NSLock()

    func show(_ picture: DecodedPicture) {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: picture.pixelBuffer, formatDescriptionOut: &format) == noErr,
            let format else { return }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: picture.pts, timescale: CMTimeScale(clamping: picture.timescale)),
            decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: picture.pixelBuffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &buffer) == noErr, let buffer else { return }
        // Live: there is no timeline to wait for.
        buffer.sampleAttachments[0][.displayImmediately] = true
        lock.withLock {
            let renderer = layer.sampleBufferRenderer
            // After sleep or a GPU reset the renderer takes nothing until it is flushed.
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
            renderer.enqueue(buffer)
        }
    }
}

/// What the stream and decoder threads leave for the main actor. It holds the latest of each thing, never a queue, so
/// a busy main thread cannot make it grow.
final class TileInbox: @unchecked Sendable {
    struct News {
        var restarted = false
        var configuredAt: Duration?
        var pictureAt: Duration?
    }

    /// Guards the news and flags below. Held only briefly: the main actor takes it.
    private let lock = NSLock()
    /// Serialises drawing with going on and off screen, so a retired stream cannot draw late. Taken before `lock`.
    private let drawing = NSLock()
    private let now: @Sendable () -> Duration
    private let screen: any TileSink
    private let wake: @Sendable () -> Void
    private var news = News()
    private var waking = false
    private var onScreen = false
    /// The newest picture of a stream that is not on screen yet.
    private var held: DecodedPicture?

    init(now: @escaping @Sendable () -> Duration, screen: any TileSink, wake: @escaping @Sendable () -> Void) {
        self.now = now
        self.screen = screen
        self.wake = wake
    }

    func picture(_ picture: DecodedPicture) {
        let time = now()
        drawing.withLock {
            var draw = false
            post {
                news.pictureAt = time
                if onScreen {
                    draw = true
                } else {
                    held = picture
                }
            }
            if draw { screen.show(picture) }
        }
    }

    func configured() {
        let time = now()
        post { news.configuredAt = time }
    }

    func restarted() {
        post {
            news.restarted = true
            // A picture from before the restart must not count as recovery.
            news.pictureAt = nil
        }
    }

    func take() -> News {
        lock.withLock {
            waking = false
            defer { news = News() }
            return news
        }
    }

    func setOnScreen(_ value: Bool) {
        drawing.withLock {
            let waiting = lock.withLock {
                onScreen = value
                defer { held = nil }
                return value ? held : nil
            }
            if let waiting { screen.show(waiting) }
        }
    }

    /// One wake-up at a time, however many pictures arrive before the main actor gets to it.
    private func post(_ change: () -> Void) {
        let first = lock.withLock {
            change()
            defer { waking = true }
            return !waking
        }
        if first { wake() }
    }
}

// MARK: - Pipeline

/// The owner calls `start()` and `stop()`; `tick()` runs the watchdogs.
@MainActor
@Observable
final class TilePipeline {
    private struct Slot {
        let quality: TileQuality
        let stream: any TileStream
        let decoder: VideoDecoder
        let inbox: TileInbox
    }

    let cameraName: String?
    @ObservationIgnored let screen = TileScreen()

    /// As of the last tick or stream event.
    private(set) var status: TileStatus = .wait
    private(set) var veil: TileVeil?
    private(set) var badge: String
    private(set) var loadingText: String?
    /// Of the stream on screen.
    var statistics: VideoDecoder.Statistics { current?.decoder.statistics ?? .init() }

    private let role: String?
    private let recorderHost: String?
    private let now: @Sendable () -> Duration
    private let decoderFactory: any VideoDecodeSessionFactory
    private let allowHardwareHEVC: Bool
    private let policy: VideoDecoder.Policy
    private let makeStream: TileStreamMaker
    private let onToast: @MainActor (String) -> Void
    private var machine: TileStatusMachine
    private var current: Slot?
    /// An HD/SD switch: it replaces `current` at its first picture.
    private var pending: Slot?

    init(cameraName: String?,
         quality: TileQuality,
         role: String?,
         recorderHost: String?,
         now: @escaping @Sendable () -> Duration,
         decoderFactory: any VideoDecodeSessionFactory = VideoToolboxSessionFactory(),
         allowHardwareHEVC: Bool = false,
         policy: VideoDecoder.Policy = .standard,
         makeStream: @escaping TileStreamMaker,
         onToast: @escaping @MainActor (String) -> Void) {
        self.cameraName = cameraName
        self.role = role
        self.recorderHost = recorderHost
        self.now = now
        self.decoderFactory = decoderFactory
        self.allowHardwareHEVC = allowHardwareHEVC
        self.policy = policy
        self.makeStream = makeStream
        self.onToast = onToast
        machine = TileStatusMachine(quality: quality, now: now())
        badge = quality.badge
        refresh()
    }

    func start() {
        guard current == nil else { return }
        machine = TileStatusMachine(quality: machine.quality, now: now())
        let slot = makeSlot(machine.quality)
        slot.inbox.setOnScreen(true)
        current = slot
        slot.stream.start()
        refresh()
    }

    func stop() {
        retire(current)
        retire(pending)
        current = nil
        pending = nil
        machine = TileStatusMachine(quality: machine.quality, now: now())
        refresh()
    }

    func tick() {
        guard let current else { return }
        current.decoder.tick()
        pending?.decoder.tick()
        drain()
        for action in machine.tick(now: now()) {
            switch action {
            case .reconnect:
                if let stream = self.current?.stream, !stream.isTerminal, !stream.isReconnecting { stream.start() }
            case let .dropUpgrade(quality):
                retire(pending)
                pending = nil
                onToast(TileStatusMachine.upgradeFailedMessage(camera: cameraName, quality: quality))
            }
        }
        refresh()
    }

    /// After system wake: reconnect at once, live or not, also a stream that is waiting out its back-off.
    func resume() {
        guard current != nil else { return }
        reconnect(machine.resume(now: now()))
    }

    /// The app became active: a live tile keeps its stream, any other reconnects at once.
    func appActivated() {
        guard current != nil else { return }
        // Pictures still waiting in the inbox count towards "live".
        drain()
        reconnect(machine.appActivated(now: now()))
    }

    func requestQuality(_ quality: TileQuality) {
        guard current != nil else {
            machine = TileStatusMachine(quality: quality, now: now())
            refresh()
            return
        }
        machine.requestQuality(quality, now: now())
        if pending?.quality != machine.pendingQuality {
            retire(pending)
            pending = machine.pendingQuality.map(makeSlot)
            pending?.stream.start()
        }
        refresh()
    }

    // MARK: Private

    private func reconnect(_ actions: [TileAction]) {
        if actions.contains(.reconnect) {
            for slot in [current, pending] {
                if let stream = slot?.stream, !stream.isTerminal { stream.start() }
            }
        }
        refresh()
    }

    private func makeSlot(_ quality: TileQuality) -> Slot {
        let inbox = TileInbox(now: now, screen: screen) { [weak self] in
            Task { @MainActor in self?.drain() }
        }
        let decoder = VideoDecoder(
            allowHardwareHEVC: allowHardwareHEVC,
            policy: policy,
            factory: decoderFactory,
            now: now,
            onPicture: { inbox.picture($0) },
            onRestart: { inbox.restarted() })
        let stream = makeStream(quality, { config in
            decoder.configure(config)
            inbox.configured()
        }, { sample in
            decoder.decode(sample)
        })
        return Slot(quality: quality, stream: stream, decoder: decoder, inbox: inbox)
    }

    private func retire(_ slot: Slot?) {
        guard let slot else { return }
        slot.inbox.setOnScreen(false)
        slot.stream.stop()
        slot.decoder.invalidate()
    }

    private func drain() {
        guard let slot = current else { return }
        let news = slot.inbox.take()
        if news.restarted { machine.decoderRestarted() }
        if let time = news.configuredAt { machine.streamReconnected(now: time) }
        if let time = news.pictureAt { machine.frameAdvanced(now: time) }
        if let next = pending, let time = next.inbox.take().pictureAt {
            retire(current)
            next.inbox.setOnScreen(true)
            current = next
            pending = nil
            machine.pendingStreamAdvanced(now: time)
        }
        refresh()
    }

    /// Writes only what changed, so a live tile does not redraw its overlays for every frame.
    private func refresh() {
        let status = machine.status(now: now())
        let veil = TileVeil.make(status: status, error: current?.stream.lastError, role: role,
                                 recorderHost: recorderHost, terminal: current?.stream.isTerminal ?? false)
        if self.status != status { self.status = status }
        if self.veil != veil { self.veil = veil }
        if badge != machine.quality.badge { badge = machine.quality.badge }
        if loadingText != machine.pendingQuality?.loadingText { loadingText = machine.pendingQuality?.loadingText }
    }
}

// MARK: - View

struct TileView: View {
    let pipeline: TilePipeline

    init(pipeline: TilePipeline) {
        self.pipeline = pipeline
    }

    var body: some View {
        ZStack {
            Color.sentinelVideoTile
            TileSurface(screen: pipeline.screen)
            if let veil = pipeline.veil {
                veilView(veil)
            }
        }
        .overlay(alignment: .topLeading) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
                .padding(DesignTokens.Spacing.sm)
        }
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                if let loading = pipeline.loadingText {
                    StatusPill(loading)
                }
                StatusPill(pipeline.badge)
            }
            .padding(DesignTokens.Spacing.sm)
        }
        .clipped()
        .help(pipeline.veil?.tooltip ?? "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pipeline.cameraName ?? "Camera")
        .accessibilityValue(pipeline.veil?.accessibilityValue ?? "Live")
        .task {
            while !Task.isCancelled {
                pipeline.tick()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            pipeline.appActivated()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)) { _ in
                pipeline.resume()
            }
    }

    private var dotColor: Color {
        switch pipeline.status {
        case .live: .sentinelLiveRed
        case .wait: Color(designColor: DesignTokens.evMotion)
        case .off: Color(designColor: DesignTokens.evVideoLoss)
        }
    }

    private func veilView(_ veil: TileVeil) -> some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            if veil.showsProgress {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "video.slash")
                    .font(.system(size: DesignTokens.Typography.title))
            }
            Text(veil.message)
                .font(.system(size: DesignTokens.Typography.small))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(Color.sentinelTextMuted)
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.sentinelVideoTile.opacity(0.78))
    }
}

private struct TileSurface: NSViewRepresentable {
    let screen: TileScreen

    func makeNSView(context: Context) -> TileSurfaceView {
        let view = TileSurfaceView()
        view.adopt(screen.layer)
        return view
    }

    func updateNSView(_ view: TileSurfaceView, context: Context) {
        view.adopt(screen.layer)
    }
}

/// Hosts the pipeline's layer, so a tile that moves to another view keeps its picture.
private final class TileSurfaceView: NSView {
    private var video: CALayer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used from a nib")
    }

    func adopt(_ layer: CALayer) {
        video = layer
        if layer.superlayer !== self.layer {
            self.layer?.addSublayer(layer)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if video?.superlayer === layer { video?.frame = bounds }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Another view may have held the layer meanwhile.
        if window != nil, let video { adopt(video) }
    }
}
