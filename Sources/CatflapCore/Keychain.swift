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

    /// Replaces the secret in place, so a failed store keeps the old one.
    public func set(_ secret: String, account: String) throws {
        var status = SecItemUpdate(
            query(account) as CFDictionary, [kSecValueData as String: Data(secret.utf8)] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(account)
            add[kSecValueData as String] = Data(secret.utf8)
            add[kSecAttrLabel as String] = "Catflap \(account)"
            status = SecItemAdd(add as CFDictionary, nil)
        }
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

    /// Whether an item is stored. Reads no secret, so it asks for no approval.
    public func has(account: String) -> Bool {
        var q = query(account)
        q[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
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

/// Where the Settings window puts the token. It is never read back to be shown.
public protocol TokenStore: Sendable {
    var isSet: Bool { get }
    func set(_ input: Data) throws
    @discardableResult func remove() throws -> Bool
}

/// The owner's GitHub token, as the Settings window and `catflap credential` keep it.
public struct GitHubCredential: TokenStore {
    public var keychain: Keychain

    public init(keychain: Keychain = Keychain()) { self.keychain = keychain }

    public var isSet: Bool { keychain.has(account: "github") }
    public func token() throws -> String? { try keychain.get(account: "github") }
    public func set(_ input: Data) throws { try keychain.set(try readGitHubToken(input), account: "github") }
    /// False if there was none.
    @discardableResult public func remove() throws -> Bool { try keychain.remove(account: "github") }
}
