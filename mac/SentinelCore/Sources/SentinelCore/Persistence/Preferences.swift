import Foundation

/// Value types stored in ``PreferenceStore`` (matches `tools/vectors/preferences.json`).
public enum PreferenceValueType: String, Sendable {
    case bool
    case int
    case double
    case string
    case stringArray
    case jsonObject
}

/// Lifetime and isolation scope for a preference key.
public enum PreferenceScope: String, Sendable {
    case global
    case account
    case window
    case memory
}

/// Metadata for a single preference key declared in `tools/vectors/preferences.json`.
public struct PreferenceSpec: Sendable, Equatable {
    public let id: String
    public let key: String
    public let type: PreferenceValueType
    public let scope: PreferenceScope
    public let hasDefault: Bool
    public let defaultBool: Bool?
    public let defaultInt: Int?
    public let defaultDouble: Double?
    public let defaultString: String?
    public let minValue: Double?
    public let maxValue: Double?
    public let description: String

    public init(
        id: String,
        key: String,
        type: PreferenceValueType,
        scope: PreferenceScope,
        hasDefault: Bool = false,
        defaultBool: Bool? = nil,
        defaultInt: Int? = nil,
        defaultDouble: Double? = nil,
        defaultString: String? = nil,
        minValue: Double? = nil,
        maxValue: Double? = nil,
        description: String
    ) {
        self.id = id
        self.key = key
        self.type = type
        self.scope = scope
        self.hasDefault = hasDefault
        self.defaultBool = defaultBool
        self.defaultInt = defaultInt
        self.defaultDouble = defaultDouble
        self.defaultString = defaultString
        self.minValue = minValue
        self.maxValue = maxValue
        self.description = description
    }
}

/// Registry of preference keys matching `tools/vectors/preferences.json` 1-to-1.
public enum PreferenceKeys: Sendable {
    public static let bellSeen = "bellSeen"
    public static let overviewOn = "overviewOn"
    public static let recorderUtcOffsetMinutes = "recorderUtcOffsetMinutes"
    public static let recorderUtcOffsetFetchedAt = "recorderUtcOffsetFetchedAt"
    public static let eventsShowThumbnails = "eventsShowThumbnails"
    public static let adjustGroupsOpen = "adjustGroupsOpen"
    public static let customFilterPreset = "customFilterPreset"
    public static let skipEmpty = "skipEmpty"
    public static let ocrPlateOnly = "ocrPlateOnly"
    public static let recorderNoticeDismissed = "recorderNoticeDismissed"
    public static let inMemoryViewState = "inMemoryViewState"
    public static let windowState = "windowState"
    public static let keepDisplayAwake = "keepDisplayAwake"
    public static let eventNotificationsOn = "eventNotificationsOn"
    public static let notificationCameraIds = "notificationCameraIds"
    public static let notificationEventKinds = "notificationEventKinds"
    public static let showDockBadge = "showDockBadge"

    public static func accountScopedKey(_ key: String, accountId: String) -> String {
        "\(key).\(accountId)"
    }

    public static let all: [PreferenceSpec] = [
        PreferenceSpec(
            id: "L-004",
            key: bellSeen,
            type: .int,
            scope: .account,
            minValue: 0,
            description: "Epoch milliseconds when the bell popover was last opened (lights the unread dot)"
        ),
        PreferenceSpec(
            id: "L-005",
            key: overviewOn,
            type: .bool,
            scope: .global,
            hasDefault: true,
            defaultBool: false,
            description: "Whether the Overview replaces the camera grid on this device"
        ),
        PreferenceSpec(
            id: "L-006",
            key: recorderUtcOffsetMinutes,
            type: .int,
            scope: .global,
            minValue: -840,
            maxValue: 840,
            description: "Last known recorder UTC offset in minutes; absent until fetched, never defaulted"
        ),
        PreferenceSpec(
            id: "L-006",
            key: recorderUtcOffsetFetchedAt,
            type: .double,
            scope: .global,
            minValue: 0,
            description: "Unix epoch seconds when recorderUtcOffsetMinutes was fetched (AC-232 24h expiry)"
        ),
        PreferenceSpec(
            id: "L-008",
            key: eventsShowThumbnails,
            type: .bool,
            scope: .global,
            hasDefault: true,
            defaultBool: true,
            description: "Show event thumbnails in Events"
        ),
        PreferenceSpec(
            id: "L-009",
            key: adjustGroupsOpen,
            type: .jsonObject,
            scope: .global,
            hasDefault: true,
            description: "Which Picture-adjustment groups are expanded"
        ),
        PreferenceSpec(
            id: "L-010",
            key: customFilterPreset,
            type: .jsonObject,
            scope: .global,
            description: "User's Custom live-filter values"
        ),
        PreferenceSpec(
            id: "L-011",
            key: skipEmpty,
            type: .bool,
            scope: .global,
            hasDefault: true,
            defaultBool: false,
            description: "Skip empty gaps in Playback"
        ),
        PreferenceSpec(
            id: "L-012",
            key: ocrPlateOnly,
            type: .bool,
            scope: .global,
            hasDefault: true,
            defaultBool: false,
            description: "Last Number plate choice in Read text"
        ),
        PreferenceSpec(
            id: "L-014",
            key: recorderNoticeDismissed,
            type: .string,
            scope: .memory,
            description: "Which recorder notice was dismissed this session (in-memory only)"
        ),
        PreferenceSpec(
            id: "L-015",
            key: inMemoryViewState,
            type: .jsonObject,
            scope: .memory,
            description: "Fit override, pending fullscreen, last Events search, cached results (in-memory only)"
        ),
        PreferenceSpec(
            id: "L-017",
            key: windowState,
            type: .jsonObject,
            scope: .window,
            description: "Last route, window frame, display, full-screen state, sidebar collapsed, Events filters"
        ),
        PreferenceSpec(
            id: "L-018",
            key: keepDisplayAwake,
            type: .bool,
            scope: .global,
            hasDefault: true,
            defaultBool: true,
            description: "Keep display awake while showing live or playing video (M-029)"
        ),
        PreferenceSpec(
            id: "L-019",
            key: eventNotificationsOn,
            type: .bool,
            scope: .account,
            hasDefault: true,
            defaultBool: false,
            description: "Event notifications enabled (M-033)"
        ),
        PreferenceSpec(
            id: "L-019",
            key: notificationCameraIds,
            type: .stringArray,
            scope: .account,
            description: "Allowed camera IDs for event notifications (null means all cameras)"
        ),
        PreferenceSpec(
            id: "L-019",
            key: notificationEventKinds,
            type: .stringArray,
            scope: .account,
            description: "Allowed event kinds for event notifications (null means all except bookmark)"
        ),
        PreferenceSpec(
            id: "L-020",
            key: showDockBadge,
            type: .bool,
            scope: .global,
            hasDefault: true,
            defaultBool: true,
            description: "Show unread event count on the Dock icon (M-037)"
        ),
    ]
}

/// Typed store for non-secret user preferences backed by an injected `UserDefaults`.
///
/// `@unchecked Sendable` is sound because `UserDefaults` is documented as thread-safe by Apple
/// and the two mutable in-memory fields (`_recorderNoticeDismissed`, `_inMemoryViewState`) are
/// accessed exclusively while holding `lock`.
public final class PreferenceStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var _recorderNoticeDismissed: String?
    private var _inMemoryViewState: [String: String] = [:]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Global booleans

    public var overviewOn: Bool {
        get { bool(forKey: PreferenceKeys.overviewOn, default: false) }
        set { defaults.set(newValue, forKey: PreferenceKeys.overviewOn) }
    }

    public var eventsShowThumbnails: Bool {
        get { bool(forKey: PreferenceKeys.eventsShowThumbnails, default: true) }
        set { defaults.set(newValue, forKey: PreferenceKeys.eventsShowThumbnails) }
    }

    public var skipEmpty: Bool {
        get { bool(forKey: PreferenceKeys.skipEmpty, default: false) }
        set { defaults.set(newValue, forKey: PreferenceKeys.skipEmpty) }
    }

    public var ocrPlateOnly: Bool {
        get { bool(forKey: PreferenceKeys.ocrPlateOnly, default: false) }
        set { defaults.set(newValue, forKey: PreferenceKeys.ocrPlateOnly) }
    }

    public var keepDisplayAwake: Bool {
        get { bool(forKey: PreferenceKeys.keepDisplayAwake, default: true) }
        set { defaults.set(newValue, forKey: PreferenceKeys.keepDisplayAwake) }
    }

    public var showDockBadge: Bool {
        get { bool(forKey: PreferenceKeys.showDockBadge, default: true) }
        set { defaults.set(newValue, forKey: PreferenceKeys.showDockBadge) }
    }

    // MARK: - Global & window JSON objects

    public var adjustGroupsOpen: [String: Bool] {
        get { defaults.dictionary(forKey: PreferenceKeys.adjustGroupsOpen) as? [String: Bool] ?? [:] }
        set { defaults.set(newValue, forKey: PreferenceKeys.adjustGroupsOpen) }
    }

    public var customFilterPreset: [String: Double]? {
        get { defaults.dictionary(forKey: PreferenceKeys.customFilterPreset) as? [String: Double] }
        set {
            if let newValue {
                defaults.set(newValue, forKey: PreferenceKeys.customFilterPreset)
            } else {
                defaults.removeObject(forKey: PreferenceKeys.customFilterPreset)
            }
        }
    }

    public var windowState: [String: String]? {
        get { defaults.dictionary(forKey: PreferenceKeys.windowState) as? [String: String] }
        set {
            if let newValue {
                defaults.set(newValue, forKey: PreferenceKeys.windowState)
            } else {
                defaults.removeObject(forKey: PreferenceKeys.windowState)
            }
        }
    }

    // MARK: - L-006 Recorder UTC offset cache

    public var recorderUtcOffsetCache: RecorderOffsetCache? {
        get {
            guard let offsetNumber = defaults.object(forKey: PreferenceKeys.recorderUtcOffsetMinutes) as? NSNumber,
                  let fetchedNumber = defaults.object(forKey: PreferenceKeys.recorderUtcOffsetFetchedAt) as? NSNumber
            else {
                return nil
            }
            let offsetMinutes = offsetNumber.intValue
            let fetchedAt = fetchedNumber.doubleValue
            guard TimeFormat.isValidOffset(minutes: offsetMinutes), fetchedAt >= 0 else {
                return nil
            }
            return RecorderOffsetCache(
                offsetMinutes: offsetMinutes,
                fetchedAt: Date(timeIntervalSince1970: fetchedAt)
            )
        }
        set {
            guard let newValue else {
                clearRecorderUtcOffsetCache()
                return
            }
            let epoch = newValue.fetchedAt.timeIntervalSince1970
            guard TimeFormat.isValidOffset(minutes: newValue.offsetMinutes), epoch >= 0 else {
                return
            }
            defaults.set(newValue.offsetMinutes, forKey: PreferenceKeys.recorderUtcOffsetMinutes)
            defaults.set(epoch, forKey: PreferenceKeys.recorderUtcOffsetFetchedAt)
        }
    }

    public func clearRecorderUtcOffsetCache() {
        defaults.removeObject(forKey: PreferenceKeys.recorderUtcOffsetMinutes)
        defaults.removeObject(forKey: PreferenceKeys.recorderUtcOffsetFetchedAt)
    }

    // MARK: - Account-scoped preferences

    public func bellSeen(accountId: String) -> Int? {
        let key = PreferenceKeys.accountScopedKey(PreferenceKeys.bellSeen, accountId: accountId)
        guard let number = defaults.object(forKey: key) as? NSNumber else { return nil }
        let value = number.intValue
        return value >= 0 ? value : nil
    }

    public func setBellSeen(_ value: Int?, accountId: String) {
        let key = PreferenceKeys.accountScopedKey(PreferenceKeys.bellSeen, accountId: accountId)
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }
        guard value >= 0 else { return }
        defaults.set(value, forKey: key)
    }

    public func eventNotificationsOn(accountId: String) -> Bool {
        let key = PreferenceKeys.accountScopedKey(PreferenceKeys.eventNotificationsOn, accountId: accountId)
        return bool(forKey: key, default: false)
    }

    public func setEventNotificationsOn(_ value: Bool, accountId: String) {
        let key = PreferenceKeys.accountScopedKey(PreferenceKeys.eventNotificationsOn, accountId: accountId)
        defaults.set(value, forKey: key)
    }

    public func notificationCameraIds(accountId: String) -> [String]? {
        let key = PreferenceKeys.accountScopedKey(PreferenceKeys.notificationCameraIds, accountId: accountId)
        return defaults.stringArray(forKey: key)
    }

    public func setNotificationCameraIds(_ value: [String]?, accountId: String) {
        let key = PreferenceKeys.accountScopedKey(PreferenceKeys.notificationCameraIds, accountId: accountId)
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    public func notificationEventKinds(accountId: String) -> [String]? {
        let key = PreferenceKeys.accountScopedKey(PreferenceKeys.notificationEventKinds, accountId: accountId)
        return defaults.stringArray(forKey: key)
    }

    public func setNotificationEventKinds(_ value: [String]?, accountId: String) {
        let key = PreferenceKeys.accountScopedKey(PreferenceKeys.notificationEventKinds, accountId: accountId)
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - Memory-only state (never written to UserDefaults)

    public var recorderNoticeDismissed: String? {
        get { lock.withLock { _recorderNoticeDismissed } }
        set { lock.withLock { _recorderNoticeDismissed = newValue } }
    }

    public var inMemoryViewState: [String: String] {
        get { lock.withLock { _inMemoryViewState } }
        set { lock.withLock { _inMemoryViewState = newValue } }
    }

    // MARK: - Reset

    public func resetAll() {
        let accountPrefixes = PreferenceKeys.all
            .filter { $0.scope == .account }
            .map { "\($0.key)." }

        for spec in PreferenceKeys.all where spec.scope == .global || spec.scope == .window {
            defaults.removeObject(forKey: spec.key)
        }

        for key in defaults.dictionaryRepresentation().keys {
            if accountPrefixes.contains(where: { key.hasPrefix($0) }) {
                defaults.removeObject(forKey: key)
            }
        }

        lock.withLock {
            _recorderNoticeDismissed = nil
            _inMemoryViewState = [:]
        }
    }

    private func bool(forKey key: String, default defaultValue: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }
}
