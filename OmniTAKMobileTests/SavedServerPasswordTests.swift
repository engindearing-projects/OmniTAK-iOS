//
//  SavedServerPasswordTests.swift
//  OmniTAKMobileTests
//
//  The passwords of a saved server (its login, its client certificate's and its truststore's)
//  belong in the keychain. The saved-server list is kept in the app's preferences, which are
//  part of every backup, so it must not carry them.
//

import XCTest
import Security
@testable import OmniTAK

/// A password store a test can make refuse a write or go unreadable.
private final class FakeSecretStore: ServerSecretStoring {
    var stored: [UUID: ServerSecrets] = [:]
    var refusesWrites = false
    var isUnreadable = false
    private(set) var writes = 0

    func read(_ id: UUID) -> ServerSecretsLookup {
        if isUnreadable { return .unreadable }
        return stored[id].map(ServerSecretsLookup.found) ?? .none
    }

    @discardableResult
    func write(_ secrets: ServerSecrets, for id: UUID) -> Bool {
        guard !refusesWrites else { return false }
        writes += 1
        stored[id] = secrets.isEmpty ? nil : secrets
        return true
    }

    func remove(_ id: UUID) {
        stored[id] = nil
    }
}

final class SavedServerPasswordTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    private let loginPassword = "login-pass-5d3e"
    private let certificatePassword = "cert-pass-91f2"
    private let truststorePassword = "ca-pass-77c1"
    private var allPasswords: [String] { [loginPassword, certificatePassword, truststorePassword] }

    override func setUp() {
        super.setUp()
        suiteName = "SavedServerPasswordTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// A server with all three passwords. Switched off, so adding it dials nothing.
    private func server(id: UUID = UUID(), host: String = "tak.example") -> TAKServer {
        TAKServer(id: id, name: "Test", host: host, port: 8089, protocolType: "ssl", useTLS: true, enabled: false,
                  certificateName: "client", certificatePassword: certificatePassword,
                  caCertificateName: "truststore", caCertificatePassword: truststorePassword,
                  username: "operator", password: loginPassword)
    }

    /// The saved-server list as it sits in the preferences.
    private func savedList() -> String {
        String(data: defaults.data(forKey: "tak_servers") ?? Data(), encoding: .utf8) ?? ""
    }

    func testTheSavedListHoldsNoPasswords() {
        let manager = ServerManager(defaults: defaults)

        manager.addServer(server())

        let list = savedList()
        XCTAssertTrue(list.contains("tak.example"), "the server was not saved")
        for password in allPasswords {
            XCTAssertFalse(list.contains(password), "the saved list in the preferences holds a password")
        }
        // The server in memory, which a connection is dialed from, still has them.
        XCTAssertEqual(manager.servers.first?.password, loginPassword)
        XCTAssertEqual(manager.servers.first?.certificatePassword, certificatePassword)
        XCTAssertEqual(manager.servers.first?.caCertificatePassword, truststorePassword)
    }

    func testThePasswordsAreBackAfterARestart() {
        let store = FakeSecretStore()
        let saved = server()
        ServerManager(defaults: defaults, secrets: store).addServer(saved)

        let afterRestart = ServerManager(defaults: defaults, secrets: store)

        XCTAssertEqual(afterRestart.servers, [saved], "a server came back from the saved list without what it was saved with")
        XCTAssertEqual(store.stored[saved.id], ServerSecrets(password: loginPassword,
                                                              certificatePassword: certificatePassword,
                                                              caCertificatePassword: truststorePassword))
    }

    /// A list saved by an older build carries the passwords. They move to the store and the
    /// list is saved again without them, the first time it is loaded.
    func testAListSavedByAnOlderBuildIsMovedOver() throws {
        let saved = server()
        defaults.set(try JSONEncoder().encode([saved]), forKey: "tak_servers")
        XCTAssertTrue(savedList().contains(loginPassword), "the fixture is not an older build's list")
        let store = FakeSecretStore()

        let manager = ServerManager(defaults: defaults, secrets: store)

        XCTAssertEqual(manager.servers, [saved])
        XCTAssertEqual(store.stored[saved.id], ServerSecrets(of: saved))
        for password in allPasswords {
            XCTAssertFalse(savedList().contains(password), "the list still holds a password after it was loaded")
        }
    }

    func testDeletingAServerRemovesItsPasswords() {
        let store = FakeSecretStore()
        let manager = ServerManager(defaults: defaults, secrets: store)
        let saved = manager.addServer(server())
        XCTAssertNotNil(store.stored[saved.id])

        manager.deleteServer(saved)

        XCTAssertNil(store.stored[saved.id], "a deleted server's passwords are still stored")
    }

    func testAPasswordTheOperatorClearsIsRemoved() {
        let store = FakeSecretStore()
        let manager = ServerManager(defaults: defaults, secrets: store)
        var saved = manager.addServer(server())

        saved.password = nil
        manager.updateServer(saved)

        XCTAssertEqual(store.stored[saved.id], ServerSecrets(certificatePassword: certificatePassword,
                                                              caCertificatePassword: truststorePassword))
        XCTAssertEqual(ServerManager(defaults: defaults, secrets: store).servers.first?.password, nil)
    }

    func testASaveThatChangesNoPasswordWritesNothing() {
        let store = FakeSecretStore()
        let manager = ServerManager(defaults: defaults, secrets: store)
        let saved = manager.addServer(server())
        let writes = store.writes

        manager.toggleServerEnabled(saved)
        manager.toggleServerEnabled(saved)

        XCTAssertEqual(store.writes, writes, "the passwords were written again by a save that did not change them")
    }

    /// When the store refuses, the passwords stay in the list as older builds saved them:
    /// better there than lost. They move over at the next save the store accepts.
    func testPasswordsAreNotLostWhenTheStoreRefusesThem() {
        let store = FakeSecretStore()
        store.refusesWrites = true
        let manager = ServerManager(defaults: defaults, secrets: store)

        let saved = manager.addServer(server())

        XCTAssertTrue(savedList().contains(loginPassword), "the passwords are in neither place")
        XCTAssertEqual(ServerManager(defaults: defaults, secrets: store).servers, [saved])

        store.refusesWrites = false
        manager.toggleServerEnabled(saved)

        XCTAssertEqual(store.stored[saved.id], ServerSecrets(of: saved))
        for password in allPasswords {
            XCTAssertFalse(savedList().contains(password))
        }
    }

    /// Before the phone's first unlock the store cannot be read. The passwords in memory are
    /// then missing, not empty, and a save must not take that for "the operator cleared them".
    func testASaveDoesNotWipePasswordsThatCouldNotBeRead() {
        let store = FakeSecretStore()
        let saved = ServerManager(defaults: defaults, secrets: store).addServer(server())
        let kept = store.stored[saved.id]
        store.isUnreadable = true

        let manager = ServerManager(defaults: defaults, secrets: store)
        XCTAssertNil(manager.servers.first?.password)
        manager.toggleServerEnabled(manager.servers[0])

        XCTAssertEqual(store.stored[saved.id], kept, "passwords that could not be read were removed by a save")
    }

    /// The launch cleanup asks this before it decides that no saved password opens a
    /// certificate file: for such a server, what is in memory says nothing about what is stored.
    func testTheManagerSaysWhosePasswordsCouldNotBeRead() {
        let store = FakeSecretStore()
        let saved = ServerManager(defaults: defaults, secrets: store).addServer(server())
        XCTAssertEqual(ServerManager(defaults: defaults, secrets: store).serversWhosePasswordsWereNotRead, [])
        store.isUnreadable = true

        let manager = ServerManager(defaults: defaults, secrets: store)
        XCTAssertEqual(manager.serversWhosePasswordsWereNotRead, [saved.id])

        // Given again by the operator: what is in memory is the truth once more.
        store.isUnreadable = false
        var edited = manager.servers[0]
        edited.certificatePassword = certificatePassword
        manager.updateServer(edited)
        XCTAssertEqual(manager.serversWhosePasswordsWereNotRead, [])
    }

    /// A manager that a test gives preferences of its own keeps passwords in memory, so the
    /// other suites never write to the simulator's keychain.
    func testAManagerWithItsOwnPreferencesLeavesTheKeychainAlone() {
        let saved = ServerManager(defaults: defaults).addServer(server())

        XCTAssertEqual(KeychainServerSecretStore.shared.read(saved.id), .none)
    }

    // MARK: The keychain store

    func testTheKeychainKeepsAndReturnsAServersPasswords() {
        let id = UUID()
        let store = KeychainServerSecretStore.shared
        defer { store.remove(id) }
        XCTAssertEqual(store.read(id), .none)

        let secrets = ServerSecrets(password: loginPassword, certificatePassword: certificatePassword)
        XCTAssertTrue(store.write(secrets, for: id))
        XCTAssertEqual(store.read(id), .found(secrets))

        let changed = ServerSecrets(certificatePassword: "another")
        XCTAssertTrue(store.write(changed, for: id))
        XCTAssertEqual(store.read(id), .found(changed))

        XCTAssertTrue(store.write(ServerSecrets(), for: id), "storing no passwords removes what was stored")
        XCTAssertEqual(store.read(id), .none)
    }

    /// A connection is dialed again, and the REST API is called, with the phone locked.
    func testTheKeychainItemCanBeReadWithThePhoneLocked() {
        let id = UUID()
        let store = KeychainServerSecretStore.shared
        defer { store.remove(id) }
        XCTAssertTrue(store.write(ServerSecrets(password: loginPassword), for: id))

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainServerSecretStore.service,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnAttributes as String: true
        ]
        var result: AnyObject?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        XCTAssertEqual((result as? [String: Any])?[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlock as String)
    }

    // MARK: Data package import

    /// The import used to pass a package's certificate passwords from one step to the next
    /// through the preferences, and print them. Its steps need a real package and save a
    /// server, so this reads the source. It skips where the source is not on disk.
    func testTheImportKeepsAPackagesPasswordsOutOfThePreferencesAndTheLog() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("OmniTAKMobile/Features/DataPackages/Services/DataPackageImportManager.swift")
        guard let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw XCTSkip("the source is not on disk here: \(url.path)")
        }

        XCTAssertFalse(source.contains("lastImportClientPassword"), "the client certificate password is passed through the preferences")
        XCTAssertFalse(source.contains("lastImportCAPassword"), "the truststore password is passed through the preferences")
        XCTAssertFalse(source.contains(#"= \(value)"#), "a preference value is printed, and two of them are passwords")
        XCTAssertFalse(source.contains("xmlString.prefix("), "the start of the preference file is printed")
    }

    /// A data package import used to leave the two certificate passwords of the last package
    /// in the preferences, for good.
    func testPasswordsAnImportLeftInThePreferencesAreRemoved() {
        defaults.set(certificatePassword, forKey: "lastImportClientPassword")
        defaults.set(truststorePassword, forKey: "lastImportCAPassword")

        _ = ServerManager(defaults: defaults)

        XCTAssertNil(defaults.object(forKey: "lastImportClientPassword"))
        XCTAssertNil(defaults.object(forKey: "lastImportCAPassword"))
    }
}
