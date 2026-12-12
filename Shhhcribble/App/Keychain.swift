import Foundation
import Security
import ShhhcribbleCore

/// The one secret the app holds: the token for the user's own mailbox.
/// Kept in the login Keychain, never in UserDefaults, a file or a log.
enum Keychain {
    private static let service = "com.shhhcribble.app.mailbox"
    private static let account = "receiver-token"

    static var mailboxToken: String? {
        get {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            let base: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(base as CFDictionary)
            guard let newValue, !newValue.isEmpty else { return }
            var add = base
            add[kSecValueData as String] = Data(newValue.utf8)
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

/// Where the recorder's mailbox address and token are read from on the Mac.
///
/// The shared iCloud Keychain item (`MailboxCredentials`, in the core) comes
/// first, so values typed on the iPhone arrive here. The old pair (the login
/// Keychain token and the `recorderMailboxURL` default) is kept in step and is
/// the fallback, because only a provisioned build can reach the shared item:
/// a Debug, CI or Developer ID build without a profile never can.
enum MailboxLogin {

    static var current: (url: URL, token: String)? {
        MailboxCredentials.load() ?? legacy
    }

    private static var legacy: (url: URL, token: String)? {
        guard let text = UserDefaults.standard.string(forKey: RecorderInbox.urlKey)?.trimmingCharacters(in: .whitespaces),
              let url = URL(string: text), url.scheme == "https", url.host != nil,
              let token = Keychain.mailboxToken else { return nil }
        return (url, token)
    }

    /// At launch. Values from the iPhone are copied into the old pair, so
    /// Settings shows them; values only here are shared, once.
    static func settle() {
        if let shared = MailboxCredentials.load() {
            if UserDefaults.standard.string(forKey: RecorderInbox.urlKey) != shared.url.absoluteString {
                UserDefaults.standard.set(shared.url.absoluteString, forKey: RecorderInbox.urlKey)
            }
            if Keychain.mailboxToken != shared.token { Keychain.mailboxToken = shared.token }
        } else {
            MailboxCredentials.migrate(legacyURL: UserDefaults.standard.string(forKey: RecorderInbox.urlKey),
                                       legacyToken: Keychain.mailboxToken)
        }
    }

    /// After an edit in Settings: share the pair as it now stands. A build
    /// that cannot reach the shared item keeps the old pair only.
    static func publish() {
        guard let pair = legacy else { return }
        try? MailboxCredentials.save(url: pair.url, token: pair.token)
    }

    /// Forget the token here and, through iCloud Keychain, on the iPhone.
    static func forget() {
        Keychain.mailboxToken = nil
        MailboxCredentials.remove()
    }
}
