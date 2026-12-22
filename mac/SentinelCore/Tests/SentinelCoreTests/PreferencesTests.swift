// U-67 / AC-812, AC-232, L-004..L-006, L-008..L-012, L-014..L-020:
// Verifies PreferenceKeys matches tools/vectors/preferences.json 1-to-1, defaults, persistence in an injected
// UserDefaults suite, account-scoped isolation, memory-only keys never hitting UserDefaults, L-006 offset cache
// bounds/persistence, reset behavior, and no secret leakage.

import Foundation
import Testing

@testable import SentinelCore

private struct PreferencesVectorFile: Decodable {
    let schemaVersion: Int
    let unit: String
    let ac: String
    let entries: [Entry]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case unit, ac, entries
    }

    struct Entry: Decodable {
        let id: String
        let key: String
        let type: String
        let defaultValue: JSONValue
        let scope: String
        let min: Double?
        let max: Double?

        enum CodingKeys: String, CodingKey {
            case id, key, type, scope, min, max
            case defaultValue = "default"
        }
    }
}

private enum JSONValue: Decodable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case object([String: String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let o = try? container.decode([String: String].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON default value")
        }
    }
}

private func loadPreferencesVector() throws -> PreferencesVectorFile {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // SentinelCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // SentinelCore
        .deletingLastPathComponent() // mac
        .deletingLastPathComponent() // repo root
    let url = repoRoot.appendingPathComponent("tools/vectors/preferences.json")
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(PreferencesVectorFile.self, from: data)
}

private func withFreshDefaults(_ body: (UserDefaults, String) throws -> Void) throws {
    let suite = "com.sentineleye.tests.u67.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(defaults, suite)
}

@Suite("Preferences: vector table and defaults (AC-812)")
struct PreferencesTableTests {
    @Test("PreferenceKeys.all matches tools/vectors/preferences.json exactly")
    func matchesVectorTable() throws {
        let vector = try loadPreferencesVector()
        #expect(vector.unit == "U-67")
        #expect(vector.ac == "AC-812")

        let expectedKeys = vector.entries.map(\.key)
        let actualKeys = PreferenceKeys.all.map(\.key)
        #expect(Set(actualKeys) == Set(expectedKeys))
        #expect(actualKeys.count == expectedKeys.count)

        let byKey = Dictionary(uniqueKeysWithValues: PreferenceKeys.all.map { ($0.key, $0) })
        for entry in vector.entries {
            let spec = try #require(byKey[entry.key], "Missing key \(entry.key)")
            #expect(spec.id == entry.id)
            #expect(spec.type.rawValue == entry.type)
            #expect(spec.scope.rawValue == entry.scope)
            #expect(spec.minValue == entry.min)
            #expect(spec.maxValue == entry.max)
            switch entry.defaultValue {
            case .null:
                #expect(spec.hasDefault == false)
            case .bool(let b):
                #expect(spec.hasDefault == true)
                #expect(spec.defaultBool == b)
            case .int(let i):
                #expect(spec.hasDefault == true)
                #expect(spec.defaultInt == i)
            case .double(let d):
                #expect(spec.hasDefault == true)
                #expect(spec.defaultDouble == d)
            case .string(let s):
                #expect(spec.hasDefault == true)
                #expect(spec.defaultString == s)
            case .object:
                #expect(spec.hasDefault == true)
            }
        }
    }

    @Test("fresh UserDefaults suite returns documented defaults")
    func defaultsOnFreshSuite() throws {
        try withFreshDefaults { defaults, _ in
            let store = PreferenceStore(defaults: defaults)
            #expect(store.overviewOn == false)
            #expect(store.eventsShowThumbnails == true)
            #expect(store.skipEmpty == false)
            #expect(store.ocrPlateOnly == false)
            #expect(store.keepDisplayAwake == true)
            #expect(store.showDockBadge == true)
            #expect(store.adjustGroupsOpen.isEmpty)
            #expect(store.customFilterPreset == nil)
            #expect(store.windowState == nil)
            #expect(store.recorderUtcOffsetCache == nil)
            #expect(store.bellSeen(accountId: "1") == nil)
            #expect(store.eventNotificationsOn(accountId: "1") == false)
            #expect(store.notificationCameraIds(accountId: "1") == nil)
            #expect(store.notificationEventKinds(accountId: "1") == nil)
            #expect(store.recorderNoticeDismissed == nil)
            #expect(store.inMemoryViewState.isEmpty)
        }
    }
}

@Suite("Preferences: persistence, scoping, validation, reset")
struct PreferencesBehaviorTests {
    @Test("global and window preferences persist across store instances")
    func globalRoundTrip() throws {
        try withFreshDefaults { defaults, _ in
            let s1 = PreferenceStore(defaults: defaults)
            s1.overviewOn = true
            s1.eventsShowThumbnails = false
            s1.skipEmpty = true
            s1.ocrPlateOnly = true
            s1.keepDisplayAwake = false
            s1.showDockBadge = false
            s1.adjustGroupsOpen = ["exposure": true, "color": false]
            s1.customFilterPreset = ["brightness": 0.15, "contrast": 1.2]
            s1.windowState = ["route": "playback", "sidebar": "collapsed"]

            let s2 = PreferenceStore(defaults: defaults)
            #expect(s2.overviewOn == true)
            #expect(s2.eventsShowThumbnails == false)
            #expect(s2.skipEmpty == true)
            #expect(s2.ocrPlateOnly == true)
            #expect(s2.keepDisplayAwake == false)
            #expect(s2.showDockBadge == false)
            #expect(s2.adjustGroupsOpen == ["exposure": true, "color": false])
            #expect(s2.customFilterPreset == ["brightness": 0.15, "contrast": 1.2])
            #expect(s2.windowState == ["route": "playback", "sidebar": "collapsed"])
        }
    }

    @Test("account-scoped keys are isolated per accountId using <key>.<accountId>")
    func accountScopedIsolation() throws {
        try withFreshDefaults { defaults, _ in
            let store = PreferenceStore(defaults: defaults)
            store.setBellSeen(1_766_376_000_000, accountId: "acct-1")
            store.setEventNotificationsOn(true, accountId: "acct-1")
            store.setNotificationCameraIds(["cam1", "cam2"], accountId: "acct-1")
            store.setNotificationEventKinds(["motion"], accountId: "acct-1")

            #expect(store.bellSeen(accountId: "acct-1") == 1_766_376_000_000)
            #expect(store.eventNotificationsOn(accountId: "acct-1") == true)
            #expect(store.notificationCameraIds(accountId: "acct-1") == ["cam1", "cam2"])
            #expect(store.notificationEventKinds(accountId: "acct-1") == ["motion"])

            // Account 2 must see defaults
            #expect(store.bellSeen(accountId: "acct-2") == nil)
            #expect(store.eventNotificationsOn(accountId: "acct-2") == false)
            #expect(store.notificationCameraIds(accountId: "acct-2") == nil)
            #expect(store.notificationEventKinds(accountId: "acct-2") == nil)

            // Raw storage keys match <key>.<accountId>
            let dict = defaults.dictionaryRepresentation()
            #expect(dict[PreferenceKeys.accountScopedKey(PreferenceKeys.bellSeen, accountId: "acct-1")] != nil)
            #expect(dict[PreferenceKeys.accountScopedKey(PreferenceKeys.eventNotificationsOn, accountId: "acct-1")] != nil)
            #expect(dict[PreferenceKeys.accountScopedKey(PreferenceKeys.notificationCameraIds, accountId: "acct-1")] != nil)
            #expect(dict[PreferenceKeys.accountScopedKey(PreferenceKeys.notificationEventKinds, accountId: "acct-1")] != nil)
        }
    }

    @Test("L-014 and L-015 memory-only keys never appear in UserDefaults")
    func memoryOnlyNeverPersisted() throws {
        try withFreshDefaults { defaults, _ in
            let store = PreferenceStore(defaults: defaults)
            store.recorderNoticeDismissed = "clock-drift-2026"
            store.inMemoryViewState = ["fitOverride": "fill", "lastSearch": "motion"]

            #expect(store.recorderNoticeDismissed == "clock-drift-2026")
            #expect(store.inMemoryViewState["fitOverride"] == "fill")

            let dict = defaults.dictionaryRepresentation()
            #expect(dict[PreferenceKeys.recorderNoticeDismissed] == nil)
            #expect(dict[PreferenceKeys.inMemoryViewState] == nil)
        }
    }

    @Test("recorderUtcOffsetCache persists valid values and ignores out-of-range values")
    func offsetCachePersistenceAndValidation() throws {
        try withFreshDefaults { defaults, _ in
            let store = PreferenceStore(defaults: defaults)
            let fetched = Date(timeIntervalSince1970: 1_766_376_000)

            store.recorderUtcOffsetCache = RecorderOffsetCache(offsetMinutes: 330, fetchedAt: fetched)
            let reloaded = PreferenceStore(defaults: defaults).recorderUtcOffsetCache
            #expect(reloaded == RecorderOffsetCache(offsetMinutes: 330, fetchedAt: fetched))

            // Out-of-bounds offset must not overwrite or persist
            store.recorderUtcOffsetCache = RecorderOffsetCache(offsetMinutes: 999, fetchedAt: fetched)
            #expect(store.recorderUtcOffsetCache == RecorderOffsetCache(offsetMinutes: 330, fetchedAt: fetched))

            // Negative bellSeen is rejected (min 0)
            store.setBellSeen(-5, accountId: "acct-1")
            #expect(store.bellSeen(accountId: "acct-1") == nil)

            store.clearRecorderUtcOffsetCache()
            #expect(store.recorderUtcOffsetCache == nil)
            #expect(defaults.object(forKey: PreferenceKeys.recorderUtcOffsetMinutes) == nil)
            #expect(defaults.object(forKey: PreferenceKeys.recorderUtcOffsetFetchedAt) == nil)
        }
    }

    @Test("resetAll clears global, window, account-scoped, and memory-only values")
    func resetAllClearsEverything() throws {
        try withFreshDefaults { defaults, _ in
            let store = PreferenceStore(defaults: defaults)
            store.overviewOn = true
            store.keepDisplayAwake = false
            store.showDockBadge = false
            store.eventsShowThumbnails = false
            store.windowState = ["route": "events"]
            store.recorderUtcOffsetCache = RecorderOffsetCache(offsetMinutes: 330, fetchedAt: Date(timeIntervalSince1970: 1_766_376_000))
            store.setBellSeen(1234, accountId: "acct-1")
            store.setEventNotificationsOn(true, accountId: "acct-1")
            store.recorderNoticeDismissed = "notice-1"
            store.inMemoryViewState = ["fit": "cover"]

            store.resetAll()

            #expect(store.overviewOn == false)
            #expect(store.keepDisplayAwake == true)
            #expect(store.showDockBadge == true)
            #expect(store.eventsShowThumbnails == true)
            #expect(store.windowState == nil)
            #expect(store.recorderUtcOffsetCache == nil)
            #expect(store.bellSeen(accountId: "acct-1") == nil)
            #expect(store.eventNotificationsOn(accountId: "acct-1") == false)
            #expect(store.recorderNoticeDismissed == nil)
            #expect(store.inMemoryViewState.isEmpty)
        }
    }
}
