//
//  CertificateStorageTests.swift
//  OmniTAKMobileTests
//
//  Where certificates are kept. A client certificate belongs in the keychain and nowhere
//  else. Documents is shown in the Files app and copied into every backup, so no .p12 and no
//  package preference file (it holds the certificate passwords) may be left there.
//
//  These run inside the app, against the simulator's own keychain and Documents. Each test
//  removes what it stores. The protection tests also change the protection class of whatever
//  certificates that simulator already holds, which is the change the app makes at launch.
//

import XCTest
import Security
@testable import OmniTAK

// MARK: - Helpers

/// Reads and sets how a stored certificate item is protected.
private enum KeychainProbe {
    private static func item(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: CertificateManager.keychainService,
            kSecAttrAccount as String: account
        ]
    }

    /// The protection class of an item in the certificate store, or nil when there is none.
    static func accessibility(account: String) -> String? {
        var query = item(account)
        query[kSecReturnAttributes as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any] else { return nil }
        return attributes[kSecAttrAccessible as String] as? String
    }

    /// Puts an item back to the protection earlier builds saved with.
    @discardableResult
    static func makeReadableOnlyWhenUnlocked(account: String) -> OSStatus {
        SecItemUpdate(item(account) as CFDictionary,
                      [kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked] as CFDictionary)
    }

    static func delete(account: String) {
        SecItemDelete(item(account) as CFDictionary)
    }
}

/// Removes what a test stored, so one run leaves nothing for the next.
private enum CertificateTestCleanup {
    /// The host name the enrollment tests enroll with. It is the start of every alias they make.
    static let enrollmentHost = "storage-test.invalid"

    static var documentsCertificates: URL {
        CertificateStorageMigration.certificatesFolder(
            in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
    }

    /// Everything an enrollment under `enrollmentHost` stored, whether or not it finished.
    static func forgetEnrollments() {
        let prefix = "tak-\(enrollmentHost)-"
        for saved in CertificateManager.shared.certificates where saved.name.hasPrefix(prefix) {
            CertificateManager.shared.deleteCertificate(id: saved.id)
            forgetKeychainItems(labelled: "\(saved.name)-ca")
            for name in ["\(saved.name).p12", "\(saved.name)-ca.p12"] {
                try? FileManager.default.removeItem(at: documentsCertificates.appendingPathComponent(name))
            }
        }
        if let left = try? FileManager.default.contentsOfDirectory(atPath: documentsCertificates.path), left.isEmpty {
            try? FileManager.default.removeItem(at: documentsCertificates)
        }
        forgetFixtureIdentity()
    }

    static func forgetKeychainItems(labelled label: String) {
        for itemClass in [kSecClassIdentity, kSecClassCertificate, kSecClassKey] {
            SecItemDelete([
                kSecClass as String: itemClass,
                kSecAttrLabel as String: label
            ] as CFDictionary)
        }
    }

    /// The fixture identity, under whatever label an earlier test or run left it. The keychain
    /// holds one certificate and one key once, so a copy left behind would make the next
    /// "store under this label" a duplicate that keeps the old label.
    static func forgetFixtureIdentity() {
        guard let identity = CertificateImportPipeline.parseIdentity(CertificateFixtures.userP12,
                                                                     password: CertificateFixtures.password) else { return }
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        var key: SecKey?
        SecIdentityCopyPrivateKey(identity, &key)

        if let certificate {
            SecItemDelete([kSecClass as String: kSecClassCertificate,
                           kSecValueRef as String: certificate] as CFDictionary)
        }
        if let key, let attributes = SecKeyCopyAttributes(key) as? [String: Any],
           let keyHash = attributes[kSecAttrApplicationLabel as String] as? Data {
            SecItemDelete([kSecClass as String: kSecClassKey,
                           kSecAttrApplicationLabel as String: keyHash] as CFDictionary)
        }
    }
}

private func files(under directory: URL) -> [URL] {
    guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return [] }
    var found: [URL] = []
    for case let url as URL in walker where !url.hasDirectoryPath {
        found.append(url)
    }
    return found
}

private func testServer(using certificate: String, password: String?, host: String = "tak.example") -> TAKServer {
    TAKServer(name: "Test", host: host, port: 8089, protocolType: "ssl", useTLS: true,
              certificateName: certificate, certificatePassword: password)
}

// MARK: - Enrollment

/// The certificate enrollment screen downloads a client certificate and a truststore. Both go
/// in the keychain. Neither may be written to Documents.
@MainActor
final class EnrollmentCertificateStorageTests: XCTestCase {

    override func setUp() async throws {
        CertificateTestCleanup.forgetEnrollments()
    }

    override func tearDown() async throws {
        CertificateTestCleanup.forgetEnrollments()
    }

    /// The truststore given here is a second copy of the client file. iOS returns nothing for a
    /// .p12 with no private key in it, so a real truststore stops the enrollment before the
    /// step these tests are about.
    private func enroll() async throws -> String {
        try await CertificateEnrollmentService().importCertificates(
            trustStoreData: CertificateFixtures.userP12,
            userCertData: CertificateFixtures.userP12,
            password: CertificateFixtures.password,
            serverHost: CertificateTestCleanup.enrollmentHost
        )
    }

    func testEnrollmentLeavesNoCertificateFileInDocuments() async throws {
        let alias = try await enroll()

        let folder = CertificateTestCleanup.documentsCertificates
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(alias).p12").path),
                       "the client certificate was written to Documents, where the Files app shows it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(alias)-ca.p12").path),
                       "the truststore was written to Documents")
    }

    /// A guard for what did not change: the saved certificate is the one a connection loads.
    func testTheEnrolledCertificateIsInTheKeychain() async throws {
        let alias = try await enroll()

        let saved = try XCTUnwrap(CertificateManager.shared.certificates.first { $0.name == alias },
                                  "enrollment saved no certificate under the alias the server names")
        XCTAssertNoThrow(try CertificateManager.shared.getIdentity(for: saved.id),
                         "the saved certificate cannot be loaded for a connection")
        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: alias), .loadable)
    }

    /// A connection that drops is dialed again with the phone locked. The certificate has to be
    /// readable then, as the certificates of the other enrollment paths are (#157).
    func testTheEnrolledCertificateCanBeReadWithThePhoneLocked() async throws {
        let alias = try await enroll()

        let saved = try XCTUnwrap(CertificateManager.shared.certificates.first { $0.name == alias })
        for account in CertificateManager.keychainAccounts(of: saved.id) {
            XCTAssertEqual(KeychainProbe.accessibility(account: account),
                           kSecAttrAccessibleAfterFirstUnlock as String,
                           "\(account) is not readable after the first unlock")
        }
    }
}

// MARK: - Data packages

/// A connection package carries the client certificate, the truststore and a preference file
/// with both passwords. Importing one puts the certificates in the keychain. The package
/// manager stores what the app shows later (overlays, icons, map caches) and nothing else.
final class DataPackageStorageTests: XCTestCase {

    /// Counts the packages handed to the server import, in place of the real import: that one
    /// saves a server and dials it.
    private final class ServerImportRecorder {
        var packages: [URL] = []
    }

    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("DataPackageStorageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: sandbox)
        super.tearDown()
    }

    private func writePackage(_ entries: [(name: String, data: Data)]) throws -> URL {
        let url = sandbox.appendingPathComponent("incoming-\(UUID().uuidString).zip")
        try TestZip.archive(entries).write(to: url)
        return url
    }

    /// Certificate files, and every kind of file the package manager treats as a config.
    private static let notToBeStored: Set<String> = ["p12", "pfx", "pem", "crt", "cer",
                                                     "pref", "yaml", "yml", "json", "xml", "plist"]

    func testAConnectionPackageLeavesNoCertificateOrConfigFileInDocuments() async throws {
        let documents = sandbox.appendingPathComponent("Documents")
        let recorder = ServerImportRecorder()
        let manager = DataPackageManager(documentsDirectory: documents,
                                         importServerFiles: { recorder.packages.append($0) })
        // The JSON and plist are lists, so applying them as settings changes nothing.
        let package = try writePackage([
            (name: "certs/user.p12", data: CertificateFixtures.userP12),
            (name: "certs/truststore.p12", data: CertificateFixtures.truststoreP12),
            (name: "certs/ca.pem", data: Data("-----BEGIN CERTIFICATE-----".utf8)),
            (name: "server.pref", data: CertificateFixtures.serverPref),
            (name: "connection.yaml", data: Data("client_p12_password: secret".utf8)),
            (name: "settings.json", data: Data("[]".utf8)),
            (name: "layout.xml", data: Data("<layout/>".utf8)),
            (name: "prefs.plist", data: Data("<plist version=\"1.0\"><array/></plist>".utf8)),
            (name: "overlay.kml", data: CertificateFixtures.overlayKML),
        ])

        let result = try await manager.importPackage(from: package)

        XCTAssertTrue(result.success)
        let stored = files(under: documents.appendingPathComponent("DataPackages"))
        XCTAssertEqual(stored.filter { Self.notToBeStored.contains($0.pathExtension.lowercased()) }
                             .map(\.lastPathComponent).sorted(), [],
                       "certificate, preference or config files were left in Documents")
        XCTAssertEqual(stored.filter { $0.lastPathComponent.hasPrefix("original") }.map(\.lastPathComponent), [],
                       "a copy of the package was left in Documents: it holds the certificates and their passwords")

        // The package is handed to the import that puts its certificates in the keychain.
        XCTAssertEqual(recorder.packages, [package])
        // What the app shows later is still stored, and the record still says what came in.
        XCTAssertEqual(stored.map(\.lastPathComponent), ["overlay.kml"])
        for expected: PackageContent in [.certificate("user.p12"), .certificate("truststore.p12"), .certificate("ca.pem"),
                                         .config("server.pref"), .config("connection.yaml"), .config("settings.json"),
                                         .config("layout.xml"), .config("prefs.plist"), .overlay("overlay.kml")] {
            XCTAssertTrue(result.package.contents.contains(expected), "the package record does not list \(expected)")
        }
    }

    /// A guard for what did not change.
    func testAPackageWithOnlyAnOverlayIsStoredAsBefore() async throws {
        let documents = sandbox.appendingPathComponent("Documents")
        let recorder = ServerImportRecorder()
        let manager = DataPackageManager(documentsDirectory: documents,
                                         importServerFiles: { recorder.packages.append($0) })
        let package = try writePackage([(name: "overlay.kml", data: CertificateFixtures.overlayKML)])

        let result = try await manager.importPackage(from: package)

        XCTAssertTrue(result.success)
        XCTAssertEqual(result.package.contents, [.overlay("overlay.kml")])
        XCTAssertTrue(files(under: documents).contains { $0.lastPathComponent == "overlay.kml" })
        XCTAssertEqual(recorder.packages, [], "a package with no server files was handed to the server import")
    }

    func testAPackageWithNothingToStoreLeavesNoFolderInDocuments() async throws {
        let documents = sandbox.appendingPathComponent("Documents")
        let recorder = ServerImportRecorder()
        let manager = DataPackageManager(documentsDirectory: documents,
                                         importServerFiles: { recorder.packages.append($0) })
        let package = try writePackage([
            (name: "certs/user.p12", data: CertificateFixtures.userP12),
            (name: "server.pref", data: CertificateFixtures.serverPref),
        ])

        let result = try await manager.importPackage(from: package)

        XCTAssertTrue(result.success)
        XCTAssertEqual(recorder.packages, [package])
        let left = try FileManager.default.contentsOfDirectory(atPath: documents.appendingPathComponent("DataPackages").path)
        XCTAssertEqual(left, [], "an empty folder for the package was left in Documents")
        // Deleting the package afterwards has nothing to remove and must not fail.
        manager.deletePackage(result.package.id)
        XCTAssertTrue(manager.packages.isEmpty)
    }
}

// MARK: - Certificates saved by earlier builds

/// Earlier builds saved a certificate so that it could be read only with the phone unlocked.
/// The copy in Documents was what a re-dial behind a locked screen used. With that copy gone,
/// the saved certificate has to be readable there itself.
final class StoredCertificateProtectionTests: XCTestCase {

    private let certificateName = "protection-test-\(UUID().uuidString.prefix(8))"

    override func tearDown() {
        for saved in CertificateManager.shared.certificates where saved.name == certificateName {
            CertificateManager.shared.deleteCertificate(id: saved.id)
        }
        super.tearDown()
    }

    /// A certificate in the store, with the protection earlier builds gave it.
    private func saveAsAnEarlierBuildDid() throws -> [String] {
        try CertificateManager.shared.saveCertificate(name: certificateName, serverURL: "https://tak.example",
                                                      username: "enrolled-user",
                                                      p12Data: CertificateFixtures.userP12,
                                                      password: CertificateFixtures.password)
        let saved = try XCTUnwrap(CertificateManager.shared.certificates.first { $0.name == certificateName })
        let accounts = CertificateManager.keychainAccounts(of: saved.id)
        for account in accounts {
            XCTAssertEqual(KeychainProbe.makeReadableOnlyWhenUnlocked(account: account), errSecSuccess)
            XCTAssertEqual(KeychainProbe.accessibility(account: account), kSecAttrAccessibleWhenUnlocked as String)
        }
        return accounts
    }

    func testEverySavedCertificateBecomesReadableAfterTheFirstUnlock() throws {
        let accounts = try saveAsAnEarlierBuildDid()

        XCTAssertTrue(CertificateManager.shared.makeStoredItemsReadableAfterFirstUnlock())

        for account in accounts {
            XCTAssertEqual(KeychainProbe.accessibility(account: account), kSecAttrAccessibleAfterFirstUnlock as String)
        }
        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: certificateName), .loadable)
    }

    func testOneSavedCertificateBecomesReadableAfterTheFirstUnlock() throws {
        let accounts = try saveAsAnEarlierBuildDid()

        XCTAssertTrue(CertificateManager.shared.makeCertificateReadableAfterFirstUnlock(named: certificateName))

        for account in accounts {
            XCTAssertEqual(KeychainProbe.accessibility(account: account), kSecAttrAccessibleAfterFirstUnlock as String)
        }
    }

    func testThereIsNothingToChangeForANameThatIsNotSaved() {
        XCTAssertFalse(CertificateManager.shared.makeCertificateReadableAfterFirstUnlock(named: certificateName))
        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: certificateName), .absent)
    }

    /// A certificate whose keychain items are gone, or whose saved password does not open its
    /// saved .p12, is as good as absent: a connection could not load it.
    func testACertificateThatCannotBeOpenedCountsAsAbsent() throws {
        let accounts = try saveAsAnEarlierBuildDid()

        // The password item now holds something that does not open the .p12.
        let passwordAccount = try XCTUnwrap(accounts.first { $0.hasPrefix("cert_password_") })
        KeychainProbe.delete(account: passwordAccount)
        XCTAssertEqual(SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: CertificateManager.keychainService,
            kSecAttrAccount as String: passwordAccount,
            kSecValueData as String: Data("not the password".utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ] as CFDictionary, nil), errSecSuccess)
        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: certificateName), .absent)

        // And with an item missing altogether.
        KeychainProbe.delete(account: passwordAccount)
        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: certificateName), .absent)
    }
}

// MARK: - The move out of Documents

/// Stands in for the keychain. A test says what it holds, whether the phone is locked, whether
/// a saved certificate's protection can be changed, which password opens a certificate file
/// and whether the keychain accepts a new item.
private final class FakeVault: CertificateVault {
    /// Certificates in the certificate store, by name.
    var held: Set<String> = []
    /// Identities in the keychain, by label.
    var identities: Set<String> = []
    var phoneIsLocked = false
    var protectionCanBeChanged = true
    var passwordThatOpensTheFile = "right"
    var keychainRefuses = false

    struct Save: Equatable {
        let name: String
        let serverURL: String
        let data: Data
        let password: String
    }
    struct StoredIdentity: Equatable {
        let label: String
        let data: Data
        let password: String
    }
    private(set) var saves: [Save] = []
    private(set) var storedIdentities: [StoredIdentity] = []
    private(set) var passwordsTried: [String] = []
    private(set) var storeWideChanges = 0
    private(set) var changedOver: [String] = []

    func storedState(ofCertificateNamed name: String) -> StoredCertificateState {
        guard held.contains(name) else { return .absent }
        return phoneIsLocked ? .unreadable : .loadable
    }

    func makeCertificateReadableAfterFirstUnlock(named name: String) -> Bool {
        guard held.contains(name), !phoneIsLocked, protectionCanBeChanged else { return false }
        changedOver.append(name)
        return true
    }

    func saveCertificate(name: String, serverURL: String, username: String, p12Data: Data, password: String) throws {
        passwordsTried.append(password)
        guard password == passwordThatOpensTheFile else { throw CertificateError.invalidCertificate }
        guard !keychainRefuses else { throw CertificateError.keychainError("refused") }
        saves.append(Save(name: name, serverURL: serverURL, data: p12Data, password: password))
        held.insert(name)
    }

    @discardableResult
    func makeStoredItemsReadableAfterFirstUnlock() -> Bool {
        storeWideChanges += 1
        return !phoneIsLocked && protectionCanBeChanged
    }

    func hasIdentity(labelled label: String) -> Bool { identities.contains(label) }

    func storeIdentity(fromP12 data: Data, password: String, label: String) throws {
        passwordsTried.append(password)
        guard password == passwordThatOpensTheFile else { throw CertificateError.invalidCertificate }
        guard !keychainRefuses else { throw CertificateError.keychainError("refused") }
        storedIdentities.append(StoredIdentity(label: label, data: data, password: password))
        identities.insert(label)
    }
}

final class CertificateStorageMigrationTests: XCTestCase {

    private var documents: URL!
    private var vault: FakeVault!
    private let package = "DataPackages/11111111-1111-1111-1111-111111111111"

    override func setUpWithError() throws {
        documents = FileManager.default.temporaryDirectory
            .appendingPathComponent("CertificateStorageMigrationTests-\(UUID().uuidString)")
            .appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        vault = FakeVault()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: documents.deletingLastPathComponent())
        super.tearDown()
    }

    @discardableResult
    private func write(_ relativePath: String, _ contents: String = "bytes") throws -> URL {
        let url = documents.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: documents.appendingPathComponent(relativePath).path)
    }

    private func migrate(servers: [TAKServer] = [], passwordsNotRead: Set<UUID> = []) -> CertificateStorageMigration.Report {
        CertificateStorageMigration.run(documents: documents, servers: servers, passwordsNotRead: passwordsNotRead, vault: vault)
    }

    // MARK: Documents/Certificates

    func testACleanInstallHasNothingToDo() {
        let report = migrate()

        var nothing = CertificateStorageMigration.Report()
        nothing.storeIsReadableAfterFirstUnlock = true
        XCTAssertEqual(report, nothing)
        XCTAssertTrue(report.isComplete)
        XCTAssertEqual(vault.storeWideChanges, 1, "the saved certificates were not changed over")
    }

    func testAFileTheCertificateStoreAlreadyHoldsIsRemoved() throws {
        try write("Certificates/tak-a.p12")
        vault.held = ["tak-a"]

        let report = migrate(servers: [testServer(using: "tak-a", password: "right")])

        XCTAssertFalse(exists("Certificates/tak-a.p12"))
        XCTAssertEqual(report.removedCertificateFiles, ["tak-a.p12"])
        XCTAssertEqual(report.movedIntoKeychain, [])
        XCTAssertEqual(vault.changedOver, ["tak-a"], "the file went before its certificate could be read behind a locked screen")
        XCTAssertEqual(vault.saves, [], "a certificate the store holds was saved a second time")
        XCTAssertFalse(exists("Certificates"), "the empty folder was left in Documents")
        XCTAssertTrue(report.isComplete)
    }

    /// A launch behind a locked screen cannot read what an earlier build saved. The file is
    /// then the only copy a re-dial can use, so it stays until the phone has been unlocked.
    func testAFileStaysWhileThePhoneIsLockedAndGoesAfterTheUnlock() throws {
        try write("Certificates/tak-a.p12")
        vault.held = ["tak-a"]
        vault.phoneIsLocked = true

        let locked = migrate(servers: [testServer(using: "tak-a", password: "right")])

        XCTAssertTrue(exists("Certificates/tak-a.p12"), "the file was removed while the keychain copy could not be read")
        XCTAssertEqual(locked.waiting, ["tak-a.p12"])
        XCTAssertFalse(locked.isComplete)

        vault.phoneIsLocked = false
        let unlocked = migrate(servers: [testServer(using: "tak-a", password: "right")])

        XCTAssertFalse(exists("Certificates/tak-a.p12"))
        XCTAssertTrue(unlocked.isComplete)
    }

    /// The store can read the certificate now, but could not give it the protection a locked
    /// phone needs. The file is still what a re-dial behind a locked screen would use.
    func testAFileStaysUntilItsCertificateCanBeReadBehindALockedScreen() throws {
        try write("Certificates/tak-a.p12")
        vault.held = ["tak-a"]
        vault.protectionCanBeChanged = false

        let report = migrate(servers: [testServer(using: "tak-a", password: "right")])

        XCTAssertTrue(exists("Certificates/tak-a.p12"))
        XCTAssertEqual(report.waiting, ["tak-a.p12"])
        XCTAssertFalse(report.isComplete)
    }

    /// A CSR-enrolled or package server loads its certificate from a keychain identity under
    /// its name, and never reached a file of that name. Documents can be written to from the
    /// Files app: a file there must not be put ahead of the identity in use.
    func testAFileIsNotPutAheadOfAnIdentityAConnectionAlreadyUses() throws {
        try write("Certificates/omnitak-cert-tak.example.p12")
        vault.identities = ["omnitak-cert-tak.example"]

        let report = migrate(servers: [testServer(using: "omnitak-cert-tak.example", password: "right")])

        XCTAssertEqual(vault.saves, [], "a file from Documents was saved over the identity the server connects with")
        XCTAssertEqual(vault.passwordsTried, [])
        XCTAssertFalse(exists("Certificates/omnitak-cert-tak.example.p12"))
        XCTAssertEqual(report.movedIntoKeychain, [])
        XCTAssertTrue(report.isComplete)
    }

    /// On a phone restored from a backup the keychain may be empty while the file and the saved
    /// server came along. The file is then all there is of that server's certificate.
    func testACertificateThatIsOnlyInAFileGoesIntoTheKeychainBeforeTheFileIsRemoved() throws {
        try write("Certificates/tak-a.p12", "the certificate")

        let report = migrate(servers: [testServer(using: "tak-a", password: "right", host: "tak.example")])

        XCTAssertEqual(vault.saves, [FakeVault.Save(name: "tak-a", serverURL: "https://tak.example",
                                                    data: Data("the certificate".utf8), password: "right")])
        XCTAssertFalse(exists("Certificates/tak-a.p12"))
        XCTAssertEqual(report.movedIntoKeychain, ["tak-a.p12"])
        XCTAssertEqual(report.removedCertificateFiles, ["tak-a.p12"])
        XCTAssertTrue(report.isComplete)
    }

    func testEachSavedPasswordIsTriedOnce() throws {
        try write("Certificates/tak-a.p12")

        _ = migrate(servers: [
            testServer(using: "tak-a", password: "wrong"),
            testServer(using: "tak-a", password: "wrong", host: "second.example"),
            testServer(using: "tak-a", password: "right", host: "third.example"),
        ])

        XCTAssertEqual(vault.passwordsTried, ["wrong", "right"])
        XCTAssertEqual(vault.saves.map(\.name), ["tak-a"])
        XCTAssertFalse(exists("Certificates/tak-a.p12"))
    }

    func testAServerSavedWithoutAPasswordTriesTheEmptyOne() throws {
        try write("Certificates/tak-a.p12")
        vault.passwordThatOpensTheFile = ""

        _ = migrate(servers: [testServer(using: "tak-a", password: nil)])

        XCTAssertEqual(vault.passwordsTried, [""])
        XCTAssertEqual(vault.saves.map(\.name), ["tak-a"])
    }

    /// The truststore copy, and the certificate of a server that has since been deleted. The
    /// caller has made sure the list of servers is the whole list (see the launch tests).
    func testAFileNoSavedServerUsesIsRemoved() throws {
        try write("Certificates/tak-a-ca.p12")
        try write("Certificates/tak-gone.p12")

        let report = migrate(servers: [testServer(using: "something-else", password: "right")])

        XCTAssertFalse(exists("Certificates/tak-a-ca.p12"))
        XCTAssertFalse(exists("Certificates/tak-gone.p12"))
        XCTAssertEqual(report.removedCertificateFiles.sorted(), ["tak-a-ca.p12", "tak-gone.p12"])
        XCTAssertEqual(vault.passwordsTried, [], "a file no server uses was offered to the keychain")
        XCTAssertFalse(exists("Certificates"))
    }

    /// No connection could have used such a file either: the loader opens it with the same password.
    func testAFileNoSavedPasswordOpensIsRemoved() throws {
        try write("Certificates/tak-a.p12")

        let report = migrate(servers: [testServer(using: "tak-a", password: "wrong")])

        XCTAssertEqual(vault.saves, [])
        XCTAssertFalse(exists("Certificates/tak-a.p12"))
        XCTAssertEqual(report.movedIntoKeychain, [])
        XCTAssertTrue(report.isComplete)
    }

    func testAFileStaysWhenTheKeychainRefusesIt() throws {
        try write("Certificates/tak-a.p12")
        vault.keychainRefuses = true

        let report = migrate(servers: [testServer(using: "tak-a", password: "right")])

        XCTAssertTrue(exists("Certificates/tak-a.p12"), "a certificate that was only in a file was removed without being saved")
        XCTAssertEqual(report.waiting, ["tak-a.p12"])
        XCTAssertEqual(report.movedIntoKeychain, [])
        XCTAssertFalse(report.isComplete)
    }

    /// The keychain would not give this server's passwords when the list was loaded, so there
    /// is none in memory for it. That is not "no saved password opens the file": the one that
    /// does may be the one that could not be read.
    func testAFileWaitsWhenItsServersPasswordsCouldNotBeRead() throws {
        try write("Certificates/tak-a.p12")
        let server = testServer(using: "tak-a", password: nil)

        let report = migrate(servers: [server], passwordsNotRead: [server.id])

        XCTAssertTrue(exists("Certificates/tak-a.p12"),
                      "a certificate that was only in a file was removed while its server's passwords could not be read")
        XCTAssertEqual(vault.saves, [])
        XCTAssertEqual(report.waiting, ["tak-a.p12"])
        XCTAssertFalse(report.isComplete)
    }

    /// Two servers name the file. One has passwords that could not be read; the other's opens it.
    func testAFileAnotherServersPasswordOpensDoesNotWait() throws {
        try write("Certificates/tak-a.p12")
        let notRead = testServer(using: "tak-a", password: nil)
        let known = testServer(using: "tak-a", password: "right", host: "second.example")

        let report = migrate(servers: [notRead, known], passwordsNotRead: [notRead.id])

        XCTAssertEqual(vault.saves.map(\.name), ["tak-a"])
        XCTAssertFalse(exists("Certificates/tak-a.p12"))
        XCTAssertEqual(report.waiting, [])
        XCTAssertTrue(report.isComplete)
    }

    /// Passwords that could not be read for some other server do not hold this file up.
    func testAFileNoSavedPasswordOpensIsStillRemovedWhenAnotherServersPasswordsCouldNotBeRead() throws {
        try write("Certificates/tak-a.p12")
        let other = testServer(using: "something-else", password: nil, host: "other.example")

        let report = migrate(servers: [testServer(using: "tak-a", password: "wrong"), other], passwordsNotRead: [other.id])

        XCTAssertFalse(exists("Certificates/tak-a.p12"))
        XCTAssertTrue(report.isComplete)
    }

    func testOtherFilesInTheFolderAreLeftAlone() throws {
        try write("Certificates/tak-gone.p12")
        try write("Certificates/notes.txt")

        _ = migrate()

        XCTAssertFalse(exists("Certificates/tak-gone.p12"))
        XCTAssertTrue(exists("Certificates/notes.txt"), "a file that is not a certificate was removed")
    }

    func testASecondRunChangesNothing() throws {
        try write("Certificates/tak-a.p12")
        try write("\(package)/certs/user.p12")
        _ = migrate(servers: [testServer(using: "tak-a", password: "right")])

        let again = migrate(servers: [testServer(using: "tak-a", password: "right")])

        XCTAssertEqual(again.removedCertificateFiles, [])
        XCTAssertEqual(again.removedPackageItems, 0)
        XCTAssertEqual(vault.saves.count, 1)
        XCTAssertTrue(again.isComplete)
    }

    // MARK: Documents/DataPackages

    func testStoredPackagesLoseTheirCertificatesConfigsAndPackageCopy() throws {
        try write("\(package)/certs/user.p12")
        try write("\(package)/certs/truststore.p12")
        try write("\(package)/certs/ca.pem")
        try write("\(package)/configs/server.pref")
        try write("\(package)/configs/settings.json")
        try write("\(package)/originalzip")
        try write("\(package)/overlays/area.kml")
        try write("\(package)/icons/pin.png")
        try write("\(package)/caches/town.mbtiles")
        try write("data_packages.json")

        // No saved server names these certificates, as after the server was deleted.
        let report = migrate()

        XCTAssertFalse(exists("\(package)/certs"), "the package's certificates are still in Documents")
        XCTAssertFalse(exists("\(package)/configs"), "the package's preference files are still in Documents")
        XCTAssertFalse(exists("\(package)/originalzip"), "the copy of the package is still in Documents")
        XCTAssertEqual(report.removedPackageItems, 5, "three certificate files, the configs folder and the package copy")
        XCTAssertEqual(vault.storedIdentities, [])
        XCTAssertTrue(report.isComplete)
        // What the app shows, and the list of packages, are untouched.
        XCTAssertTrue(exists("\(package)/overlays/area.kml"))
        XCTAssertTrue(exists("\(package)/icons/pin.png"))
        XCTAssertTrue(exists("\(package)/caches/town.mbtiles"))
        XCTAssertTrue(exists("data_packages.json"))
    }

    /// A package's client certificate is loaded from a keychain identity under the file's base
    /// name. With the identity there, the stored file is a spare copy.
    func testAPackageCertificateTheKeychainHasIsRemoved() throws {
        try write("\(package)/certs/user.p12")
        vault.identities = ["user"]

        let report = migrate(servers: [testServer(using: "user", password: "right")])

        XCTAssertFalse(exists("\(package)/certs"))
        XCTAssertEqual(vault.storedIdentities, [], "an identity the keychain has was stored again")
        XCTAssertEqual(report.movedIntoKeychain, [])
    }

    /// A phone restored from a backup that did not carry the keychain: the saved server and the
    /// stored file came along, the identity did not.
    func testAPackageCertificateASavedServerStillNeedsGoesIntoTheKeychainFirst() throws {
        try write("\(package)/certs/user.p12", "the certificate")
        try write("\(package)/certs/truststore.p12")
        try write("\(package)/configs/server.pref")

        let report = migrate(servers: [testServer(using: "user", password: "right")])

        XCTAssertEqual(vault.storedIdentities, [FakeVault.StoredIdentity(label: "user", data: Data("the certificate".utf8),
                                                                         password: "right")])
        XCTAssertEqual(report.movedIntoKeychain, ["11111111-1111-1111-1111-111111111111/certs/user.p12"])
        XCTAssertFalse(exists("\(package)/certs"))
        XCTAssertFalse(exists("\(package)/configs"))
        XCTAssertTrue(report.isComplete)
    }

    func testAPackageCertificateWaitsWhenTheKeychainRefusesIt() throws {
        try write("\(package)/certs/user.p12")
        try write("\(package)/configs/server.pref")
        try write("\(package)/originalzip")
        vault.keychainRefuses = true

        let report = migrate(servers: [testServer(using: "user", password: "right")])

        XCTAssertTrue(exists("\(package)/certs/user.p12"), "a certificate that was only in a file was removed without being stored")
        XCTAssertEqual(report.waiting, ["11111111-1111-1111-1111-111111111111/certs/user.p12"])
        XCTAssertFalse(report.isComplete)
        // The password a later run needs is the one saved with the server, so these still go.
        XCTAssertFalse(exists("\(package)/configs"))
        XCTAssertFalse(exists("\(package)/originalzip"))
    }

    func testAPackageCertificateWaitsWhenItsServersPasswordsCouldNotBeRead() throws {
        try write("\(package)/certs/user.p12")
        try write("\(package)/configs/server.pref")
        let server = testServer(using: "user", password: nil)

        let report = migrate(servers: [server], passwordsNotRead: [server.id])

        XCTAssertTrue(exists("\(package)/certs/user.p12"),
                      "a certificate that was only in a file was removed while its server's passwords could not be read")
        XCTAssertEqual(vault.storedIdentities, [])
        XCTAssertEqual(report.waiting, ["11111111-1111-1111-1111-111111111111/certs/user.p12"])
        XCTAssertFalse(report.isComplete)
        // The password is the one stored for the server, so the package's own copy of it still goes.
        XCTAssertFalse(exists("\(package)/configs"))
    }

    /// Documents is the user's folder too. Only what an earlier build stored is removed.
    func testWhatIsNotAStoredPackageIsLeftAlone() throws {
        try write("DataPackages/TeamA/original-roster.zip")
        try write("DataPackages/TeamA/certs/mine.p12")
        try write("DataPackages/TeamA/configs/notes.pref")
        try write("\(package)/original-notes.txt")
        try write("DataPackages/loose.zip")

        let report = migrate()

        XCTAssertTrue(exists("DataPackages/TeamA/original-roster.zip"))
        XCTAssertTrue(exists("DataPackages/TeamA/certs/mine.p12"))
        XCTAssertTrue(exists("DataPackages/TeamA/configs/notes.pref"))
        XCTAssertTrue(exists("\(package)/original-notes.txt"))
        XCTAssertTrue(exists("DataPackages/loose.zip"))
        XCTAssertEqual(report.removedPackageItems, 0)
    }
}

// MARK: - When the move runs

/// The move decides which files nothing uses from the saved servers and certificates. Between
/// a restart of the phone and its first unlock those read as "none", so it must not run then,
/// and must not open the stores that would remember that empty answer.
final class CertificateStorageMoveLaunchTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var runs = 0

    override func setUp() {
        super.setUp()
        suiteName = "CertificateStorageMoveLaunchTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        runs = 0
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func launch(readable: Bool, leaving waiting: [String] = [], storeChanged: Bool = true) -> CertificateStorageMigration.Progress {
        CertificateStorageMigration.launch(defaults: defaults, protectedDataIsReadable: readable) {
            runs += 1
            var report = CertificateStorageMigration.Report()
            report.waiting = waiting
            report.storeIsReadableAfterFirstUnlock = storeChanged
            return report
        }
    }

    func testNothingRunsBeforeThePhoneHasBeenUnlocked() {
        XCTAssertEqual(launch(readable: false), .notThisLaunch)

        XCTAssertEqual(runs, 0, "the move ran on saved data that could not be read")
        XCTAssertFalse(CertificateStorageMigration.hasFinished(defaults: defaults))
    }

    func testAFinishedMoveIsRemembered() {
        XCTAssertEqual(launch(readable: true), .finished)
        XCTAssertEqual(runs, 1)
        XCTAssertTrue(CertificateStorageMigration.hasFinished(defaults: defaults))

        XCTAssertEqual(launch(readable: true), .finished)
        XCTAssertEqual(runs, 1, "a finished move ran again")
    }

    func testAMoveThatLeftFilesWaitingRunsAgain() {
        XCTAssertEqual(launch(readable: true, leaving: ["tak-a.p12"]), .waiting)
        XCTAssertFalse(CertificateStorageMigration.hasFinished(defaults: defaults))

        XCTAssertEqual(launch(readable: true), .finished)
        XCTAssertEqual(runs, 2)
    }

    func testAMoveThatCouldNotChangeTheSavedCertificatesRunsAgain() {
        XCTAssertEqual(launch(readable: true, storeChanged: false), .waiting)
        XCTAssertFalse(CertificateStorageMigration.hasFinished(defaults: defaults))
    }
}

final class ProtectedDataTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ProtectedDataTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    func testNoPreferencesFileMeansNothingHasBeenSaved() {
        XCTAssertTrue(ProtectedData.isReadable(preferencesFile: folder.appendingPathComponent("none.plist")))
    }

    func testAPreferencesFileThatOpensIsReadable() throws {
        let file = folder.appendingPathComponent("app.plist")
        try Data("saved".utf8).write(to: file)

        XCTAssertTrue(ProtectedData.isReadable(preferencesFile: file))
    }

    /// The file is there and will not open: what the phone does before its first unlock.
    func testAPreferencesFileThatWillNotOpenIsNotReadable() throws {
        let file = folder.appendingPathComponent("app.plist")
        try Data("saved".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }

        XCTAssertFalse(ProtectedData.isReadable(preferencesFile: file))
    }

    func testWithNoPreferencesLocationNothingIsTakenAsReadable() {
        XCTAssertFalse(ProtectedData.isReadable(preferencesFile: nil))
    }

    func testTheAppsOwnPreferencesFileIsWhereTheSavedServersAre() throws {
        let file = try XCTUnwrap(ProtectedData.preferencesFile)
        XCTAssertEqual(file.lastPathComponent, "\(try XCTUnwrap(Bundle.main.bundleIdentifier)).plist")
        XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, "Preferences")
    }
}

/// `OmniTAKMobileApp.init` has to run the move before anything that can dial a server. A launch
/// cannot be driven from a unit test, so this reads the source. It skips where the source is
/// not on disk (a test run on a device).
final class CertificateStorageMoveWiringTests: XCTestCase {

    func testTheMoveRunsFirstAtLaunchAndAgainWhenTheAppComesToTheFront() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("OmniTAKMobile/Core/App/OmniTAKMobileApp.swift")
        guard let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw XCTSkip("the source is not on disk here: \(url.path)")
        }

        let initBody = try XCTUnwrap(source.range(of: "    init() {"))
        let move = try XCTUnwrap(source.range(of: "CertificateStorageMigration.runAtLaunch()"),
                                 "the app does not run the move at launch")
        let firstSingleton = try XCTUnwrap(source.range(of: ".shared", range: initBody.upperBound..<source.endIndex))
        XCTAssertLessThan(move.lowerBound, firstSingleton.lowerBound,
                          "something is created before the move has run")
        XCTAssertGreaterThan(move.lowerBound, initBody.lowerBound)
        XCTAssertNotNil(source.range(of: "CertificateStorageMigration.runAgainIfWaiting()"),
                        "a launch behind a locked screen is never finished")
    }
}

// MARK: - The move, with the real keychain

final class CertificateStorageMigrationKeychainTests: XCTestCase {

    private var documents: URL!
    private let certificateName = "tak-migration-test-\(UUID().uuidString.prefix(8))"
    private let package = "DataPackages/22222222-2222-2222-2222-222222222222"

    private var certificatesFolder: URL { CertificateStorageMigration.certificatesFolder(in: documents) }
    private var server: TAKServer { testServer(using: certificateName, password: CertificateFixtures.password) }

    override func setUpWithError() throws {
        documents = FileManager.default.temporaryDirectory
            .appendingPathComponent("CertificateStorageMigrationKeychainTests-\(UUID().uuidString)")
            .appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: certificatesFolder, withIntermediateDirectories: true)
        CertificateTestCleanup.forgetFixtureIdentity()
    }

    override func tearDown() {
        for saved in CertificateManager.shared.certificates where saved.name == certificateName {
            CertificateManager.shared.deleteCertificate(id: saved.id)
        }
        CertificateTestCleanup.forgetKeychainItems(labelled: certificateName)
        CertificateTestCleanup.forgetFixtureIdentity()
        try? FileManager.default.removeItem(at: documents.deletingLastPathComponent())
        super.tearDown()
    }

    private func writeCertificateFile() throws -> URL {
        let file = certificatesFolder.appendingPathComponent("\(certificateName).p12")
        try CertificateFixtures.userP12.write(to: file)
        return file
    }

    private func migrate(servers: [TAKServer]) -> CertificateStorageMigration.Report {
        CertificateStorageMigration.run(documents: documents, servers: servers, vault: CertificateManager.shared)
    }

    /// The usual case on a phone that enrolled with an earlier build: the certificate is in the
    /// store with the old protection, and its copy is in Documents.
    func testAnEarlierBuildsCertificateIsChangedOverAndItsFileRemoved() throws {
        try CertificateManager.shared.saveCertificate(name: certificateName, serverURL: "https://tak.example",
                                                      username: "enrolled-user",
                                                      p12Data: CertificateFixtures.userP12,
                                                      password: CertificateFixtures.password)
        let saved = try XCTUnwrap(CertificateManager.shared.certificates.first { $0.name == certificateName })
        let accounts = CertificateManager.keychainAccounts(of: saved.id)
        accounts.forEach { KeychainProbe.makeReadableOnlyWhenUnlocked(account: $0) }
        let file = try writeCertificateFile()

        let report = migrate(servers: [server])

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(report.removedCertificateFiles, ["\(certificateName).p12"])
        XCTAssertEqual(report.movedIntoKeychain, [], "a certificate the store holds was saved again")
        for account in accounts {
            XCTAssertEqual(KeychainProbe.accessibility(account: account), kSecAttrAccessibleAfterFirstUnlock as String)
        }
        XCTAssertEqual(CertificateManager.shared.certificates.filter { $0.name == certificateName }.count, 1)
        XCTAssertNoThrow(try CertificateManager.shared.getIdentity(for: saved.id))
    }

    func testACertificateThatIsOnlyInAFileEndsUpInTheKeychain() throws {
        let file = try writeCertificateFile()

        let report = migrate(servers: [server])

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(report.movedIntoKeychain, ["\(certificateName).p12"])
        let saved = try XCTUnwrap(CertificateManager.shared.certificates.first { $0.name == certificateName },
                                  "the certificate is in neither place now")
        XCTAssertNoThrow(try CertificateManager.shared.getIdentity(for: saved.id))
        for account in CertificateManager.keychainAccounts(of: saved.id) {
            XCTAssertEqual(KeychainProbe.accessibility(account: account), kSecAttrAccessibleAfterFirstUnlock as String)
        }
    }

    /// A phone restored from a backup that did not carry the keychain still lists the
    /// certificate, with nothing behind it. The file is then all there is of it.
    func testACertificateListedWithNothingBehindItIsSavedAgainFromTheFile() throws {
        try CertificateManager.shared.saveCertificate(name: certificateName, serverURL: "https://tak.example",
                                                      username: "enrolled-user",
                                                      p12Data: CertificateFixtures.userP12,
                                                      password: CertificateFixtures.password)
        let listed = try XCTUnwrap(CertificateManager.shared.certificates.first { $0.name == certificateName })
        CertificateManager.keychainAccounts(of: listed.id).forEach(KeychainProbe.delete(account:))
        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: certificateName), .absent)
        let file = try writeCertificateFile()

        let report = migrate(servers: [server])

        XCTAssertEqual(report.movedIntoKeychain, ["\(certificateName).p12"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let records = CertificateManager.shared.certificates.filter { $0.name == certificateName }
        XCTAssertEqual(records.count, 1, "the record with nothing behind it is still listed, and a connection would find it first")
        XCTAssertNoThrow(try CertificateManager.shared.getIdentity(for: try XCTUnwrap(records.first).id))
    }

    func testAFileTheWrongPasswordIsSavedForIsRemovedAndNothingIsStored() throws {
        let file = try writeCertificateFile()

        let report = migrate(servers: [testServer(using: certificateName, password: "not the password")])

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(report.movedIntoKeychain, [])
        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: certificateName), .absent)
    }

    /// The same restored phone, for a server that came from a data package: its certificate is
    /// loaded from a keychain identity under the file's base name.
    func testAStoredPackagesCertificateEndsUpAsAKeychainIdentity() throws {
        let file = documents.appendingPathComponent("\(package)/certs/\(certificateName).p12")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try CertificateFixtures.userP12.write(to: file)
        XCTAssertFalse(CertificateManager.shared.hasIdentity(labelled: certificateName))

        let report = migrate(servers: [server])

        XCTAssertEqual(report.movedIntoKeychain, ["22222222-2222-2222-2222-222222222222/certs/\(certificateName).p12"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(CertificateManager.shared.hasIdentity(labelled: certificateName),
                      "the identity a connection loads for this server is not in the keychain")
        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: certificateName), .absent,
                       "a package certificate was put in the certificate store, which a connection reads first")
    }
}
