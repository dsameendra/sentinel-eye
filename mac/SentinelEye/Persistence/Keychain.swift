// Legacy file-based Keychain implementation conforming to KeychainStoring (U-27 / AC-234).
// Uses kSecUseDataProtectionKeychain = false and a designated-requirement ACL when enabled.
// Never logs or includes secret values in errors.

import Foundation
import Security
import SentinelCore

public final class Keychain: KeychainStoring, @unchecked Sendable {
    public let policy: KeychainPolicy
    // Concurrent queue so a single hung SecItem* call on securityd cannot permanently
    // wedge all future read/write/delete operations behind a FIFO serial queue.
    private let queue = DispatchQueue(
        label: "com.sentineleye.keychain",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public init(policy: KeychainPolicy = .failClosedDefault) {
        self.policy = policy
    }

    public func read(service: String, account: String) async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [policy] in
                var readQuery = Self.baseQuery(service: service, account: account, policy: policy)
                readQuery[kSecReturnData as String] = kCFBooleanTrue
                readQuery[kSecMatchLimit as String] = kSecMatchLimitOne

                var result: CFTypeRef?
                let status = SecItemCopyMatching(readQuery as CFDictionary, &result)
                switch status {
                case errSecSuccess:
                    guard let data = result as? Data,
                          let string = String(data: data, encoding: .utf8) else {
                        continuation.resume(throwing: KeychainError.corruptData)
                        return
                    }
                    continuation.resume(returning: string)
                case errSecItemNotFound:
                    continuation.resume(returning: nil)
                default:
                    continuation.resume(throwing: Self.mapStatus(status))
                }
            }
        }
    }

    public func write(_ value: String, service: String, account: String) async throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.corruptData
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [policy] in
                let query = Self.baseQuery(service: service, account: account, policy: policy)
                var addQuery = query
                addQuery[kSecValueData as String] = data
                // macOS ignores kSecAttrAccessible on the legacy file-based keychain.
                if policy.useDataProtectionKeychain {
                    addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                }

                // Build and verify the DR-bound ACL BEFORE deleting any existing valid item.
                if policy.requiresDesignatedRequirementACL {
                    guard let access = Self.createSelfAccess(label: service) else {
                        continuation.resume(throwing: KeychainError.accessDenied)
                        return
                    }
                    addQuery[kSecAttrAccess as String] = access
                }

                let deleteStatus = SecItemDelete(query as CFDictionary)
                if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
                    continuation.resume(throwing: Self.mapStatus(deleteStatus))
                    return
                }

                let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
                if addStatus == errSecSuccess {
                    continuation.resume(returning: ())
                } else {
                    continuation.resume(throwing: Self.mapStatus(addStatus))
                }
            }
        }
    }

    public func delete(service: String, account: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [policy] in
                let query = Self.baseQuery(service: service, account: account, policy: policy)
                let status = SecItemDelete(query as CFDictionary)
                if status == errSecSuccess || status == errSecItemNotFound {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: Self.mapStatus(status))
                }
            }
        }
    }

    private static func baseQuery(service: String, account: String, policy: KeychainPolicy) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: policy.useDataProtectionKeychain,
        ]
        if !policy.useDataProtectionKeychain {
            query[kSecAttrSynchronizable as String] = kCFBooleanFalse
        }
        return query
    }

    private static func createSelfAccess(label: String) -> SecAccess? {
        // Legacy file-based keychain ACL APIs are marked deprecated in favor of the
        // Data Protection keychain, which AC-234 intentionally avoids. Look them up
        // via dlsym to preserve strict warnings-as-errors without weakening the ACL.
        typealias TrustedAppFn = @convention(c) (
            UnsafePointer<CChar>?,
            UnsafeMutablePointer<Unmanaged<SecTrustedApplication>?>
        ) -> OSStatus
        typealias AccessCreateFn = @convention(c) (
            CFString,
            CFArray?,
            UnsafeMutablePointer<Unmanaged<SecAccess>?>
        ) -> OSStatus

        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let trustedAppSym = dlsym(rtldDefault, "SecTrustedApplicationCreateFromPath"),
              let accessCreateSym = dlsym(rtldDefault, "SecAccessCreate") else {
            return nil
        }

        let trustedAppCreate = unsafeBitCast(trustedAppSym, to: TrustedAppFn.self)
        let accessCreate = unsafeBitCast(accessCreateSym, to: AccessCreateFn.self)

        var trustedAppRef: Unmanaged<SecTrustedApplication>?
        let appStatus = trustedAppCreate(nil, &trustedAppRef)
        guard appStatus == errSecSuccess, let trustedApp = trustedAppRef?.takeRetainedValue() else {
            return nil
        }

        var accessRef: Unmanaged<SecAccess>?
        let accessStatus = accessCreate(label as CFString, [trustedApp] as CFArray, &accessRef)
        guard accessStatus == errSecSuccess, let access = accessRef?.takeRetainedValue() else {
            return nil
        }
        return access
    }

    private static func mapStatus(_ status: OSStatus) -> KeychainError {
        switch status {
        case errSecItemNotFound:
            return .itemNotFound
        case errSecAuthFailed, errSecUserCanceled:
            return .accessDenied
        case errSecInteractionNotAllowed:
            return .locked
        default:
            return .osStatus(status)
        }
    }
}
