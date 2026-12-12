import Foundation
import Security

/// The mailbox address and receiver token, shared between the Mac and the
/// iPhone through iCloud Keychain, so they are typed on one device only.
///
/// One item holds both (JSON), so they always arrive together. It is
/// synchronizable, in the data-protection keychain and in the shared access
/// group, which **needs a provisioned build**: a build signed without a
/// profile (Debug, CI, a Developer ID release before the release profile)
/// gets `errSecMissingEntitlement` from every call here. `load` then returns
/// nil and `save` throws, and each app keeps its own fallback.
///
/// The token never goes in a URL, a file, UserDefaults or a log.
public enum MailboxCredentials {

    public static let accessGroup = "L9T3PX7HVH.com.shhhcribble.shared"
    static let service = "com.shhhcribble.mailbox"
    static let account = "receiver"

    public struct KeychainError: LocalizedError, Equatable {
        public let status: OSStatus
        public var errorDescription: String? {
            status == errSecMissingEntitlement
                ? "This build can’t use iCloud Keychain."
                : "Keychain error \(status)."
        }
    }

    private struct Payload: Codable {
        let url: String
        let token: String
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: kCFBooleanTrue!,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
        ]
    }

    /// The shared address and token, or nil when there is none, the build
    /// cannot reach it, or what is stored is not a valid https address with a
    /// token.
    public static func load() -> (url: URL, token: String)? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return decode(data)
    }

    public static func save(url: URL, token: String) throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isUsable(url), !token.isEmpty else { throw KeychainError(status: errSecParam) }
        let data = try encode(url: url, token: token)
        let update = SecItemUpdate(baseQuery as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError(status: update) }
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    /// Removes the shared item, on every device it has reached.
    public static func remove() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    /// Copy values kept the old way into the shared item, once: only when
    /// the shared item is missing and both old values are usable. Returns
    /// whether it wrote. The old values are left where they are.
    @discardableResult
    public static func migrate(legacyURL: String?, legacyToken: String?) -> Bool {
        guard load() == nil,
              let text = legacyURL?.trimmingCharacters(in: .whitespaces),
              let url = URL(string: text), isUsable(url),
              let token = legacyToken, !token.isEmpty else { return false }
        return (try? save(url: url, token: token)) != nil
    }

    // MARK: - Pure parts

    static func isUsable(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host != nil
    }

    static func decode(_ data: Data) -> (url: URL, token: String)? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let url = URL(string: payload.url), isUsable(url),
              !payload.token.isEmpty else { return nil }
        return (url, payload.token)
    }

    static func encode(url: URL, token: String) throws -> Data {
        try JSONEncoder().encode(Payload(url: url.absoluteString, token: token))
    }
}
