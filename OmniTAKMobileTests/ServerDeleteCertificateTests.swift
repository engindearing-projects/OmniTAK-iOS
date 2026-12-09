//
//  ServerDeleteCertificateTests.swift
//  OmniTAKMobileTests
//
//  Deleting a server removes the certificate that was stored for it. It used to stay in the
//  keychain for good, with no server left to use it. A certificate another saved server
//  still names stays.
//

import XCTest
import Security
@testable import OmniTAK

/// Records what a deleted server's certificates were removed under.
private final class RecordingCertificateStore: ServerCertificateStore {
    private(set) var removedClientCertificates: [String] = []
    private(set) var removedTruststores: [String] = []
    /// The names in use that came with each truststore removal.
    private(set) var keptWithTruststores: [Set<String>] = []

    func removeClientCertificate(named name: String) { removedClientCertificates.append(name) }
    func removeTruststore(named name: String, keeping namesInUse: Set<String>) {
        removedTruststores.append(name)
        keptWithTruststores.append(namesInUse)
    }
}

final class ServerDeleteCertificateTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: RecordingCertificateStore!

    override func setUp() {
        super.setUp()
        suiteName = "ServerDeleteCertificateTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        store = RecordingCertificateStore()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// Switched off, so adding it dials nothing.
    private func server(host: String, port: UInt16 = 8089, certificate: String? = nil, truststore: String? = nil) -> TAKServer {
        TAKServer(name: host, host: host, port: port, protocolType: "ssl", useTLS: true, enabled: false,
                  certificateName: certificate, caCertificateName: truststore)
    }

    private func manager() -> ServerManager {
        ServerManager(defaults: defaults, certificates: store)
    }

    func testDeletingAServerRemovesItsCertificateAndItsTruststore() {
        let manager = manager()
        let alpha = manager.addServer(server(host: "alpha.example", certificate: "omnitak-cert-alpha.example",
                                             truststore: "omnitak-cert-alpha.example-ca"))

        manager.deleteServer(alpha)

        XCTAssertEqual(store.removedClientCertificates, ["omnitak-cert-alpha.example"])
        XCTAssertEqual(store.removedTruststores, ["omnitak-cert-alpha.example-ca"])
    }

    /// CSR enrollment names the certificate after the host, so two ports of one host share it.
    func testACertificateAnotherServerStillUsesIsKept() {
        let manager = manager()
        let first = manager.addServer(server(host: "tak.example", port: 8089, certificate: "omnitak-cert-tak.example",
                                             truststore: "omnitak-cert-tak.example-ca"))
        let second = manager.addServer(server(host: "tak.example", port: 8090, certificate: "omnitak-cert-tak.example",
                                              truststore: "omnitak-cert-tak.example-ca"))

        manager.deleteServer(first)

        XCTAssertEqual(store.removedClientCertificates, [], "a certificate the other server connects with was removed")
        XCTAssertEqual(store.removedTruststores, [])

        manager.deleteServer(second)

        XCTAssertEqual(store.removedClientCertificates, ["omnitak-cert-tak.example"])
        XCTAssertEqual(store.removedTruststores, ["omnitak-cert-tak.example-ca"])
    }

    func testOnlyTheDeletedServersCertificateIsRemoved() {
        let manager = manager()
        let alpha = manager.addServer(server(host: "alpha.example", certificate: "alpha", truststore: "shared-ca"))
        manager.addServer(server(host: "bravo.example", certificate: "bravo", truststore: "shared-ca"))

        manager.deleteServer(alpha)

        XCTAssertEqual(store.removedClientCertificates, ["alpha"])
        XCTAssertEqual(store.removedTruststores, [], "a truststore the other server checks its server against was removed")
    }

    /// A truststore's certificates are stored under its name and under the name with a
    /// number. Another server's truststore can have just such a name ("ca-2" beside "ca"), and
    /// what is stored under it is that server's.
    func testAnotherServersTruststoreIsNotTakenForANumberedPartOfThisOne() {
        let labels: Set<String> = ["ca", "ca-1", "ca-2", "ca-2-1", "ca-root", "other"]

        XCTAssertEqual(ServerCertificateRemoval.labels(ofTruststore: "ca", among: labels, keeping: []),
                       ["ca", "ca-1", "ca-2"])
        XCTAssertEqual(ServerCertificateRemoval.labels(ofTruststore: "ca", among: labels, keeping: ["ca-2", "user"]),
                       ["ca", "ca-1"], "the first certificate of another server's truststore was removed")
    }

    func testTheNamesTheRemainingServersUseGoWithATruststoreRemoval() {
        let manager = manager()
        let alpha = manager.addServer(server(host: "alpha.example", certificate: "alpha", truststore: "ca"))
        manager.addServer(server(host: "bravo.example", certificate: "bravo", truststore: "ca-2"))

        manager.deleteServer(alpha)

        XCTAssertEqual(store.removedTruststores, ["ca"])
        XCTAssertEqual(store.keptWithTruststores, [["bravo", "ca-2"]])
    }

    func testAServerWithNoCertificateRemovesNothing() {
        let manager = manager()
        let plain = manager.addServer(server(host: "plain.example"))
        let blank = manager.addServer(server(host: "blank.example", certificate: "", truststore: " "))

        manager.deleteServer(plain)
        manager.deleteServer(blank)

        XCTAssertEqual(store.removedClientCertificates, [])
        XCTAssertEqual(store.removedTruststores, [])
    }

    func testTheRuleByItself() {
        let deleted = server(host: "a.example", certificate: "a", truststore: "a-ca")

        var unused = ServerCertificateRemoval.unused(after: deleted, remaining: [])
        XCTAssertEqual(unused.clientCertificate, "a")
        XCTAssertEqual(unused.truststore, "a-ca")

        // Both kinds of name are labels in the one keychain: a name another server uses in
        // either role is in use.
        unused = ServerCertificateRemoval.unused(after: deleted, remaining: [server(host: "b.example", certificate: "a-ca", truststore: "a")])
        XCTAssertNil(unused.clientCertificate)
        XCTAssertNil(unused.truststore)

        unused = ServerCertificateRemoval.unused(after: deleted, remaining: [server(host: "b.example", certificate: "a", truststore: "other")])
        XCTAssertNil(unused.clientCertificate)
        XCTAssertEqual(unused.truststore, "a-ca")
    }

    func testWhichKeychainLabelsBelongToATruststore() {
        for label in ["tak-ca", "tak-ca-0", "tak-ca-1", "tak-ca-12"] {
            XCTAssertTrue(ServerCertificateRemoval.isLabel(label, ofTruststore: "tak-ca"), "\(label) was not taken")
        }
        for label in ["tak-ca-", "tak-ca-other", "tak-ca-1a", "tak-ca2", "tak", "other-tak-ca", ""] {
            XCTAssertFalse(ServerCertificateRemoval.isLabel(label, ofTruststore: "tak-ca"), "\(label) was taken")
        }
    }

    /// A manager that a test gives preferences of its own removes nothing from the keychain.
    func testAManagerWithItsOwnPreferencesLeavesTheKeychainAlone() throws {
        let name = "delete-test-\(UUID().uuidString.prefix(8))"
        try CertificateManager.shared.saveCertificate(name: name, serverURL: "https://tak.example", username: "enrolled-user",
                                                      p12Data: CertificateFixtures.userP12, password: CertificateFixtures.password)
        defer {
            for saved in CertificateManager.shared.certificates where saved.name == name {
                CertificateManager.shared.deleteCertificate(id: saved.id)
            }
        }
        let manager = ServerManager(defaults: defaults)

        manager.deleteServer(manager.addServer(server(host: "tak.example", certificate: name)))

        XCTAssertEqual(CertificateManager.shared.storedState(ofCertificateNamed: name), .loadable)
    }
}

// MARK: - The keychain

final class KeychainServerCertificateStoreTests: XCTestCase {

    private let certificateName = "delete-test-\(UUID().uuidString.prefix(8))"
    private var otherLabel: String { "\(certificateName)-again" }
    private let store = KeychainServerCertificateStore.shared

    override func setUp() {
        super.setUp()
        CertificateFixtures.removeFromKeychain()
    }

    override func tearDown() {
        store.removeClientCertificate(named: certificateName)
        store.removeClientCertificate(named: otherLabel)
        store.removeTruststore(named: certificateName, keeping: [])
        CertificateFixtures.removeFromKeychain()
        super.tearDown()
    }

    /// The certificate enrollment screen keeps a .p12 and its password in the certificate store.
    func testACertificateInTheCertificateStoreIsRemoved() throws {
        try CertificateManager.shared.saveCertificate(name: certificateName, serverURL: "https://tak.example", username: "enrolled-user",
                                                      p12Data: CertificateFixtures.userP12, password: CertificateFixtures.password)
        let saved = try XCTUnwrap(CertificateManager.shared.certificates.first { $0.name == certificateName })

        store.removeClientCertificate(named: certificateName)

        XCTAssertFalse(CertificateManager.shared.certificates.contains { $0.name == certificateName })
        XCTAssertThrowsError(try CertificateManager.shared.loadCertificate(id: saved.id), "the .p12 or its password is still in the keychain")
    }

    /// CSR enrollment and data package import keep an identity under the name.
    func testAnIdentityUnderTheNameIsRemovedWithItsKey() throws {
        try CertificateManager.shared.storeIdentity(fromP12: CertificateFixtures.userP12,
                                                    password: CertificateFixtures.password, label: certificateName)
        UserDefaults.standard.set(certificateName, forKey: "csr_key_tag_\(certificateName)")
        UserDefaults.standard.set(Data([1]), forKey: "csr_cert_data_\(certificateName)")
        XCTAssertTrue(CertificateManager.shared.hasIdentity(labelled: certificateName))

        store.removeClientCertificate(named: certificateName)

        XCTAssertFalse(CertificateManager.shared.hasIdentity(labelled: certificateName))
        XCTAssertNil(UserDefaults.standard.object(forKey: "csr_key_tag_\(certificateName)"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "csr_cert_data_\(certificateName)"))
        // The key went with it: the same identity can be stored again and is found under its
        // new label. Had the key stayed, this would be a duplicate that kept the old one.
        try CertificateManager.shared.storeIdentity(fromP12: CertificateFixtures.userP12,
                                                    password: CertificateFixtures.password, label: otherLabel)
        XCTAssertTrue(CertificateManager.shared.hasIdentity(labelled: otherLabel))
    }

    func testATruststoresCertificatesAndItsRecordedChainAreRemoved() throws {
        let chain = CertificateFixtures.certificateChain
        XCTAssertEqual(chain.count, 2, "the fixture is expected to hold a client certificate and its CA")
        for (label, certificate) in [(certificateName, chain[0]), ("\(certificateName)-1", chain[1])] {
            XCTAssertEqual(SecItemAdd([
                kSecClass as String: kSecClassCertificate,
                kSecValueRef as String: certificate,
                kSecAttrLabel as String: label,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
            ] as CFDictionary, nil), errSecSuccess)
        }
        EnrolledCAChain.save(chain.map { SecCertificateCopyData($0) as Data }, caName: certificateName)
        XCTAssertNotNil(DirectTCPSender.loadCACertificates(name: certificateName))
        XCTAssertTrue(hasCertificate(labelled: "\(certificateName)-1"))

        store.removeTruststore(named: certificateName, keeping: [])

        XCTAssertNil(DirectTCPSender.loadCACertificates(name: certificateName), "the truststore of a deleted server can still be loaded")
        XCTAssertFalse(hasCertificate(labelled: certificateName))
        XCTAssertFalse(hasCertificate(labelled: "\(certificateName)-1"), "the second certificate of the truststore is still stored")
        XCTAssertNil(EnrolledCAChain.load(caName: certificateName))
    }

    private func hasCertificate(labelled label: String) -> Bool {
        SecItemCopyMatching([
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label
        ] as CFDictionary, nil) == errSecSuccess
    }
}
