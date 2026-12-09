//
//  ServerSecretStore.swift
//  OmniTAKMobile
//
//  The passwords of a saved server live in the keychain. The saved-server list is kept in
//  the app's preferences, which are part of every backup, and carries none of them.
//

import Foundation
import Security

// MARK: - A server's passwords

/// The passwords that belong to one saved server.
struct ServerSecrets: Codable, Equatable {
    /// The login password: enrollment, and the REST API when it asks for one.
    var password: String?
    /// The password of the client certificate's .p12.
    var certificatePassword: String?
    /// The password of the truststore's .p12.
    var caCertificatePassword: String?

    init(password: String? = nil, certificatePassword: String? = nil, caCertificatePassword: String? = nil) {
        self.password = password
        self.certificatePassword = certificatePassword
        self.caCertificatePassword = caCertificatePassword
    }

    /// The passwords a server record carries.
    init(of server: TAKServer) {
        self.init(password: server.password,
                  certificatePassword: server.certificatePassword,
                  caCertificatePassword: server.caCertificatePassword)
    }

    var isEmpty: Bool {
        password == nil && certificatePassword == nil && caCertificatePassword == nil
    }

    /// A server record with these passwords in place of its own.
    func applied(to server: TAKServer) -> TAKServer {
        var record = server
        record.password = password
        record.certificatePassword = certificatePassword
        record.caCertificatePassword = caCertificatePassword
        return record
    }
}

extension TAKServer {
    /// This record as it is written to the saved list: without its passwords.
    var withoutSecrets: TAKServer {
        ServerSecrets().applied(to: self)
    }
}

// MARK: - Where they are kept

/// What a store has for one server.
enum ServerSecretsLookup: Equatable {
    case found(ServerSecrets)
    /// Nothing is stored for that server.
    case none
    /// The store will not answer now: the phone has not been unlocked since it started.
    case unreadable
}

protocol ServerSecretStoring: AnyObject {
    func read(_ id: UUID) -> ServerSecretsLookup
    /// Stores the passwords of a server, or removes what is stored for it when there are none.
    /// False when the store refused, and nothing has changed.
    @discardableResult
    func write(_ secrets: ServerSecrets, for id: UUID) -> Bool
    func remove(_ id: UUID)
}

/// The keychain. Its items are readable after the first unlock, because a connection is dialed
/// again, and the REST API is called, with the phone locked.
final class KeychainServerSecretStore: ServerSecretStoring {
    static let shared = KeychainServerSecretStore()

    /// The keychain service every saved server's passwords are filed under.
    static let service = "com.omnitak.mobile.server-passwords"

    private func item(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString
        ]
    }

    func read(_ id: UUID) -> ServerSecretsLookup {
        var query = item(id)
        query[kSecReturnData as String] = true
        var result: AnyObject?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data,
                  let secrets = try? JSONDecoder().decode(ServerSecrets.self, from: data) else {
                // Something is stored that is not what this writes: as good as nothing.
                return .none
            }
            return .found(secrets)
        case errSecItemNotFound:
            return .none
        default:
            return .unreadable
        }
    }

    @discardableResult
    func write(_ secrets: ServerSecrets, for id: UUID) -> Bool {
        guard !secrets.isEmpty else {
            let status = SecItemDelete(item(id) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        guard let data = try? JSONEncoder().encode(secrets) else { return false }
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        // Change the item that is there, so nothing is lost if the change is refused.
        let updated = SecItemUpdate(item(id) as CFDictionary, values as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        return SecItemAdd(item(id).merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }

    func remove(_ id: UUID) {
        SecItemDelete(item(id) as CFDictionary)
    }
}

/// Keeps passwords in memory only. A `ServerManager` that a test gives preferences of its own
/// gets one of these, so it never touches the simulator's keychain either.
final class InMemoryServerSecretStore: ServerSecretStoring {
    private var stored: [UUID: ServerSecrets] = [:]

    func read(_ id: UUID) -> ServerSecretsLookup {
        stored[id].map(ServerSecretsLookup.found) ?? .none
    }

    @discardableResult
    func write(_ secrets: ServerSecrets, for id: UUID) -> Bool {
        stored[id] = secrets.isEmpty ? nil : secrets
        return true
    }

    func remove(_ id: UUID) {
        stored[id] = nil
    }
}
