// Session storage for runs that must leave the user's Keychain alone: scratch data directories and Debug backends.

import Foundation
import SentinelCore

actor MemoryKeychain: KeychainStoring {
    private var values: [String: String] = [:]

    func read(service: String, account: String) async throws -> String? {
        values["\(service)/\(account)"]
    }

    func write(_ value: String, service: String, account: String) async throws {
        values["\(service)/\(account)"] = value
    }

    func delete(service: String, account: String) async throws {
        values["\(service)/\(account)"] = nil
    }
}
