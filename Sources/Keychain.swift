import Foundation
import Security
import LocalAuthentication

enum KeychainStore {
    private static let service = "local.freeapi.apikey"

    private static func baseQuery(account: String, synchronizable: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if synchronizable {
            query[kSecAttrSynchronizable as String] = kCFBooleanTrue
        }
        return query
    }

    enum Lookup {
        case found(String, legacy: Bool)
        case missing
        case authorizationRequired
        case unavailable(Int32)
    }

    private static let legacyLock = NSLock()

    static func existing(account: String, interactive: Bool) -> Lookup {
        let cloud = read(account: account, synchronizable: true, interactive: interactive)
        guard case .missing = cloud else { return cloud }
        // An older local item is eligible only when there is no synced item.
        // A denied, locked or unavailable cloud keychain is never an invitation to fall back.
        guard legacyLock.lock(before: Date().addingTimeInterval(1)) else { return .unavailable(errSecNotAvailable) }
        defer { legacyLock.unlock() }
        if interactive { return read(account: account, synchronizable: false, interactive: true) }
        return withSilentLegacyAccess {
            read(account: account, synchronizable: false, interactive: false)
        } ?? .authorizationRequired
    }

    private static func read(account: String, synchronizable: Bool, interactive: Bool) -> Lookup {
        var query = baseQuery(account: account, synchronizable: synchronizable)
        if synchronizable && !interactive {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
                return .unavailable(errSecDecode)
            }
            return .found(value, legacy: !synchronizable)
        case errSecItemNotFound: return .missing
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
            return .authorizationRequired
        default: return .unavailable(status)
        }
    }

    // LAContext only covers the data protection keychain. For old login items
    // suppress the legacy Security UI for this call and restore the previous state.
    private static func withSilentLegacyAccess<Result>(_ action: () -> Result) -> Result? {
        var allowed: DarwinBoolean = false
        guard SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return nil }
        defer { _ = SecKeychainSetUserInteractionAllowed(allowed.boolValue) }
        return action()
    }

    /// Copy only after the owner opts in. Never replace an existing, different cloud value.
    static func importLegacy(_ value: String, account: String) -> Bool {
        guard !value.isEmpty else { return false }
        var item = baseQuery(account: account, synchronizable: true)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        item[kSecValueData as String] = Data(value.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { return false }
        if case let .found(saved, _) = read(account: account, synchronizable: true, interactive: false) {
            return saved == value
        }
        return false
    }

    @discardableResult
    static func write(_ value: String, account: String) -> Bool {
        if value.isEmpty { return delete(account: account) }
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        let query = baseQuery(account: account, synchronizable: true)
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var addQuery = query
        for (key, item) in attributes { addQuery[key] = item }
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        let cloud = SecItemDelete(baseQuery(account: account, synchronizable: true) as CFDictionary)
        guard cloud == errSecSuccess || cloud == errSecItemNotFound else { return false }
        guard legacyLock.try() else { return false }
        defer { legacyLock.unlock() }
        return withSilentLegacyAccess {
            let local = SecItemDelete(baseQuery(account: account, synchronizable: false) as CFDictionary)
            return local == errSecSuccess || local == errSecItemNotFound
        } ?? false
    }
}
