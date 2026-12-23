import Foundation
import Testing
@testable import SentinelCore

private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [Int] = []
    func add(_ id: Int) { lock.withLock { ids.append(id) } }
    var all: [Int] { lock.withLock { ids } }
}

@Suite("Thumbnail cache")
struct ThumbnailCacheTests {
    @Test("an answer that may change is asked for again", arguments: [
        APIError.serviceUnavailable(detail: "Couldn't generate a thumbnail"),
        APIError.clockUnknown(detail: "TZ_UNKNOWN"),
        APIError.rateLimited(retryAfter: nil, detail: "slow down"),
    ])
    func transientStatusIsNotKept(error: APIError) async {
        let asked = Asked()
        let loader = EventThumbnailLoader(isEnabled: { true }) { id in
            asked.add(id)
            throw error
        }
        #expect(await loader.load(eventID: 1) == .failed)
        #expect(await loader.load(eventID: 1) == .failed)
        #expect(asked.all == [1, 1])
    }

    @Test("a dropped connection is asked again, and can then succeed")
    func droppedConnectionIsNotKept() async {
        let asked = Asked()
        let loader = EventThumbnailLoader(isEnabled: { true }) { id in
            asked.add(id)
            if asked.all.count == 1 { throw VerifiedConnectionError.connectionClosed }
            return Data("jpg".utf8)
        }
        #expect(await loader.load(eventID: 1) == .failed)
        #expect(await loader.load(eventID: 1) == .loaded(Data("jpg".utf8)))
    }

    @Test("the cache holds no more than its capacity, dropping the oldest")
    func capacity() async {
        let asked = Asked()
        let loader = EventThumbnailLoader(capacity: 2, isEnabled: { true }) { id in
            asked.add(id)
            return Data([UInt8(id)])
        }
        for id in [1, 2, 3] { _ = await loader.load(eventID: id) }
        _ = await loader.load(eventID: 3)
        _ = await loader.load(eventID: 2)
        #expect(asked.all == [1, 2, 3])
        _ = await loader.load(eventID: 1)
        #expect(asked.all == [1, 2, 3, 1])
    }
}
