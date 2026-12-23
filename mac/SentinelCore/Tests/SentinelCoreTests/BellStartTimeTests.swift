import Foundation
import Testing
@testable import SentinelCore

@Suite struct BellStartTimeTests {
    /// The bell's tooltip names the recorder's clock time (AC-811), so each item keeps the event's start.
    @Test func anItemKeepsItsEventsStart() async throws {
        let start = "2026-12-17T03:35:03+00:00"
        let event = try JSONDecoder().decode(EventDTO.self, from: Data(
            #"{"id":1,"channel":1,"kind":"motion","start_utc":"\#(start)","end_utc":"\#(start)","attrs_json":null}"#.utf8
        ))
        let now = try #require(TimeFormat.parseISO8601("2026-12-17T04:00:00+00:00"))
        let suite = "bell-start-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = BellModel(
            principal: AppPrincipal(role: .admin, sessionKind: .person), accountID: "1",
            store: PreferenceStore(defaults: defaults)
        ) { _ in [event] }

        await model.refresh(cameras: [], now: now)

        #expect(await model.snapshot.items.map(\.startUtc) == [start])
    }
}
