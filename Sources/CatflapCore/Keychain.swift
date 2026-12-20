import CatflapShared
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
        // Deny on macOS's prompt answers one or the other.
        if status == errSecUserCanceled || status == errSecAuthFailed { throw KeychainDenied() }
        guard status == errSecSuccess, let data = item as? Data, let s = String(data: data, encoding: .utf8) else {
            throw CatflapError("could not read the keychain: \(Self.message(status))")
        }
        return s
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

/// A person pressed Deny on macOS's keychain prompt.
public struct KeychainDenied: Error, CustomStringConvertible {
    public init() {}
    public var description: String { "access denied" }
}

/// Where every keychain call of the app runs: one serial queue, never the
/// main thread. macOS can hold a call until a person answers its prompt.
public struct KeychainQueue: Sendable {
    private let queue = DispatchQueue(label: "com.delicatematter.catflap.keychain")

    public init() {}

    public func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async -> Result<T, any Error> {
        await withCheckedContinuation { c in queue.async { c.resume(returning: Result { try body() }) } }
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

/// A typed value that `readGitHubToken` refuses, named beside the field.
public struct NotAToken: Error, CustomStringConvertible {
    public init() {}
    public var description: String { "Not a token" }
}

/// Where the token is kept. It is never read back to be shown.
public protocol TokenStore: Sendable {
    /// Nil if there is none. May wait for a person's answer to a prompt.
    func token() throws -> String?
    func set(_ input: Data) throws
    @discardableResult func remove() throws -> Bool
}

/// Secrets by account. Tests use a stand-in: a test that reaches the login
/// keychain can raise a prompt or ask to unlock it.
public protocol SecretStore: Sendable {
    func set(_ secret: String, account: String) throws
    func get(account: String) throws -> String?
    func remove(account: String) throws -> Bool
}

extension Keychain: SecretStore {}

/// The owner's GitHub token, as the Settings window and `catflap credential` keep it.
public struct GitHubCredential: TokenStore {
    public var store: any SecretStore

    public init(store: any SecretStore = Keychain()) { self.store = store }

    public func token() throws -> String? { try store.get(account: "github") }
    public func set(_ input: Data) throws { try store.set(try readGitHubToken(input), account: "github") }
    /// False if there was none.
    @discardableResult public func remove() throws -> Bool { try store.remove(account: "github") }
}
