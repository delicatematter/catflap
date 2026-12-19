import Foundation
import Security

/// The owner's secrets, in the login keychain under the app's bundle id. The
/// data protection keychain refuses an ad hoc build (errSecMissingEntitlement):
/// it needs a keychain access group, which needs a provisioning profile.
public struct Keychain: Sendable {
    public var service: String

    public init(service: String = "com.delicatematter.catflap") { self.service = service }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func set(_ secret: String, account: String) throws {
        SecItemDelete(query(account) as CFDictionary)
        var add = query(account)
        add[kSecValueData as String] = Data(secret.utf8)
        add[kSecAttrLabel as String] = "Catflap \(account)"
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw CatflapError("could not store it in the keychain: \(Self.message(status))") }
    }

    /// Nil if there is none.
    public func get(account: String) throws -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, let s = String(data: data, encoding: .utf8) else {
            throw CatflapError("could not read the keychain: \(Self.message(status))")
        }
        return s
    }

    /// The VM host's try at reading `account`, with no dialog: `read`, `none`
    /// if nothing is stored, or `denied`.
    func probe(account: String) -> String {
        // A dialog would wait for the owner.
        SecKeychainSetUserInteractionAllowed(false)
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        switch SecItemCopyMatching(q as CFDictionary, &item) {
        case errSecSuccess: return "read"
        case errSecItemNotFound: return "none"
        default: return "denied"
        }
    }

    /// False if there was none.
    public func remove(account: String) throws -> Bool {
        let status = SecItemDelete(query(account) as CFDictionary)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw CatflapError("could not remove it: \(Self.message(status))") }
        return true
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }
}

/// A GitHub token as the owner pastes it: one line of letters, digits and `_`.
/// Anything else would end up in an HTTP header.
public func readGitHubToken(_ input: Data) throws -> String {
    guard input.count <= 1024, let text = String(data: input, encoding: .utf8) else {
        throw CatflapError("that is not a GitHub token")
    }
    let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard token.wholeMatch(of: /[A-Za-z0-9_]{20,255}/) != nil else { throw CatflapError("that is not a GitHub token") }
    return token
}
