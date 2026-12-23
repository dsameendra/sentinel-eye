// Thumbnails, at most two in flight (AC-503(1), F-092; web/js/events.js:418-433). Each one can cost a recorder
// playback session, so what the server has settled is remembered and nothing is fetched for a card that is gone.

import Foundation

public enum EventThumbnail: Equatable, Sendable {
    case notRequested
    case loaded(Data)
    case failed
}

public actor EventThumbnailLoader {
    private static let slots = 2
    public static let defaultCapacity = 300

    private let isEnabled: @Sendable () -> Bool
    private let fetch: @Sendable (Int) async throws -> Data
    private let capacity: Int
    private var results: [Int: EventThumbnail] = [:]
    /// The keys of `results`, oldest first.
    private var order: [Int] = []
    private var running = 0
    private var nextTicket = 0
    private var queue: [(ticket: Int, continuation: CheckedContinuation<Bool, Never>)] = []

    public init(
        capacity: Int = EventThumbnailLoader.defaultCapacity,
        isEnabled: @escaping @Sendable () -> Bool,
        fetch: @escaping @Sendable (Int) async throws -> Data
    ) {
        self.capacity = capacity
        self.isEnabled = isEnabled
        self.fetch = fetch
    }

    /// Never throws. A card cancelled while queued gets `.notRequested`.
    public func load(eventID: Int) async -> EventThumbnail {
        guard isEnabled() else { return .notRequested }
        if let known = results[eventID] { return known }
        guard await acquireSlot() else { return .notRequested }
        defer { releaseSlot() }
        guard isEnabled(), !Task.isCancelled else { return .notRequested }
        if let known = results[eventID] { return known }
        // Its own task: once asked for, the answer is wanted next time even if this card scrolled away.
        let request = Task { [fetch] in try await fetch(eventID) }
        let result: EventThumbnail
        do {
            result = .loaded(try await request.value)
        } catch is CancellationError {
            return .notRequested
        } catch {
            // A busy recorder, a blocked one or a dropped connection may answer next time.
            guard Self.isDefinitive(error) else { return .failed }
            result = .failed
        }
        remember(result, for: eventID)
        return result
    }

    /// There is no such event, or the server broke on this one.
    private static func isDefinitive(_ error: any Error) -> Bool {
        guard let status = (error as? APIError)?.status else { return false }
        return status == 404 || status == 500
    }

    private func remember(_ result: EventThumbnail, for eventID: Int) {
        if results.updateValue(result, forKey: eventID) == nil { order.append(eventID) }
        while order.count > capacity {
            results[order.removeFirst()] = nil
        }
    }

    private func acquireSlot() async -> Bool {
        if running < Self.slots {
            running += 1
            return true
        }
        nextTicket += 1
        let ticket = nextTicket
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    queue.append((ticket, continuation))
                }
            }
        } onCancel: {
            Task { await self.leaveQueue(ticket) }
        }
    }

    private func leaveQueue(_ ticket: Int) {
        guard let index = queue.firstIndex(where: { $0.ticket == ticket }) else { return }
        queue.remove(at: index).continuation.resume(returning: false)
    }

    /// Hands the slot to the next in line, if there is one.
    private func releaseSlot() {
        if queue.isEmpty {
            running -= 1
        } else {
            queue.removeFirst().continuation.resume(returning: true)
        }
    }
}
