import Foundation

/// Bidirectional lookup between backend channel IDs and recorder channel numbers.
///
/// Strictly backed by `settings.channels` — never derives IDs such as `"c" + n`.
/// When duplicate channel numbers or IDs exist, the first entry wins.
public struct ChannelMap: Equatable, Sendable {
    public let channels: [ChannelDTO]
    private let byID: [String: ChannelDTO]
    private let byNumber: [Int: ChannelDTO]

    public init(channels: [ChannelDTO]) {
        self.channels = channels
        var idMap: [String: ChannelDTO] = [:]
        var numberMap: [Int: ChannelDTO] = [:]
        for ch in channels {
            if idMap[ch.id] == nil {
                idMap[ch.id] = ch
            }
            if numberMap[ch.channel] == nil {
                numberMap[ch.channel] = ch
            }
        }
        self.byID = idMap
        self.byNumber = numberMap
    }

    public func channel(forID id: String) -> ChannelDTO? {
        byID[id]
    }

    public func channel(forNumber number: Int) -> ChannelDTO? {
        byNumber[number]
    }

    public func id(forChannelNumber number: Int) -> String? {
        byNumber[number]?.id
    }

    public func channelNumber(forID id: String) -> Int? {
        byID[id]?.channel
    }

    public func displayName(forChannelNumber number: Int) -> String {
        if let name = byNumber[number]?.name, !name.isEmpty {
            return name
        }
        return "Channel \(number)"
    }

    public func displayName(forID id: String) -> String {
        if let name = byID[id]?.name, !name.isEmpty {
            return name
        }
        return id
    }
}
