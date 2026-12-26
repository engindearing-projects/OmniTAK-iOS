//
//  CertificateHandlingTests.swift
//  OmniTAKMobileTests
//
//  Regression tests for certificate handling functionality.
//  Ensures certificate import/export doesn't break with future changes.
//
//  These tests cover:
//  - Certificate format conversion
//  - CSR generation configuration
//  - Certificate manager state
//  - Keychain operations (mocked)
//

import XCTest
import Security
@testable import OmniTAK

// MARK: - CSR Generator Tests

class CSRGeneratorTests: XCTestCase {

    var generator: CSRGenerator!

    override func setUp() {
        super.setUp()
        generator = CSRGenerator()
    }

    override func tearDown() {
        generator = nil
        super.tearDown()
    }

    func testGeneratorInitialization() {
        XCTAssertNotNil(generator)
    }

    // Note: Actual CSR generation tests would require keychain access
    // which may not be available in unit test environment
}

// MARK: - Certificate Format Converter Tests
//
// (The original tests here exercised static isPEMFormat/stripPEMHeaders/
// isValidBase64 helpers that no longer exist — the converter's real API is
// instance `detectFormat(_:password:)`. Rewritten against that.)

class CertificateFormatConverterTests: XCTestCase {

    let converter = CertificateFormatConverter()

    func testDetectFormat_GarbageDataIsNotPKCS12() {
        // 'T' != 0x30, so this fails the ASN.1 SEQUENCE check.
        let info = converter.detectFormat(Data("This is not a certificate".utf8))
        XCTAssertEqual(info.issueDescription, "Not a valid PKCS#12 file")
        XCTAssertFalse(info.needsConversion)
        XCTAssertFalse(info.isLegacyFormat)
    }

    func testDetectFormat_EmptyData() {
        let info = converter.detectFormat(Data())
        XCTAssertEqual(info.issueDescription, "Not a valid PKCS#12 file")
        XCTAssertFalse(info.needsConversion)
    }

    func testDetectFormat_RC2LegacyOIDDetected() {
        // ASN.1 SEQUENCE header + the RC2-40-CBC OID (2a 86 48 86 f7 0d
        // 01 05 06) the converter scans for — the classic legacy-OpenSSL
        // p12 that SecPKCS12Import rejects on iOS.
        var data = Data([0x30, 0x82, 0x01, 0x00])
        data.append(Data([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x05, 0x06]))
        data.append(Data(repeating: 0x00, count: 32))
        let info = converter.detectFormat(data)
        XCTAssertTrue(info.isLegacyFormat, "RC2-40-CBC must be flagged legacy")
        XCTAssertEqual(info.encryptionAlgorithm, "RC2-40-CBC")
    }

    func testDetectFormat_UnknownAlgorithmAssumesModern() {
        // Valid SEQUENCE header but no known OID → modern assumption,
        // conversion only attempted if direct import fails.
        var data = Data([0x30, 0x82, 0x01, 0x00])
        data.append(Data(repeating: 0x00, count: 64))
        let info = converter.detectFormat(data)
        XCTAssertFalse(info.isLegacyFormat)
    }
}

// MARK: - Certificate Manager Tests

class CertificateManagerTests: XCTestCase {

    var manager: CertificateManager!

    override func setUp() {
        super.setUp()
        manager = CertificateManager.shared
    }

    func testManagerSingleton() {
        let manager1 = CertificateManager.shared
        let manager2 = CertificateManager.shared
        XCTAssertTrue(manager1 === manager2)
    }

    func testCertificatesArrayExists() {
        // Should have a certificates array (may be empty)
        XCTAssertNotNil(manager.certificates)
    }

    // MARK: - Certificate Model Tests
    //
    // (Originally written against a StoredCertificate model that doesn't
    // exist — the real model is TAKCertificate.)

    func testTAKCertificateCreation() {
        let cert = TAKCertificate(
            id: UUID(),
            name: "Test Certificate",
            serverURL: "tak.example.com",
            username: "testuser",
            createdDate: Date(),
            expiryDate: Date().addingTimeInterval(365 * 24 * 60 * 60),
            issuer: "CN=TestCA",
            isValid: true
        )

        XCTAssertEqual(cert.name, "Test Certificate")
        XCTAssertEqual(cert.username, "testuser")
        XCTAssertTrue(cert.isValid)
        XCTAssertEqual(cert.displayName, "Test Certificate (testuser)")
    }

    func testTAKCertificateExpiry() {
        let expired = TAKCertificate(
            id: UUID(),
            name: "Expired",
            serverURL: "tak.example.com",
            username: "user",
            createdDate: Date().addingTimeInterval(-2 * 365 * 24 * 60 * 60),
            expiryDate: Date().addingTimeInterval(-24 * 60 * 60),
            issuer: nil,
            isValid: true
        )
        XCTAssertTrue(expired.isExpired)
    }

    func testTAKCertificateNoExpiryNeverExpires() {
        let cert = TAKCertificate(
            id: UUID(),
            name: "No Expiry",
            serverURL: "tak.example.com",
            username: "user",
            createdDate: Date(),
            expiryDate: nil,
            issuer: nil,
            isValid: true
        )
        XCTAssertFalse(cert.isExpired)
    }
}

// MARK: - Certificate Import Pipeline Tests

class CertificateImportPipelineTests: XCTestCase {

    func testPipelineInitialization() {
        // The pipeline is plain-init (no singleton).
        let pipeline = CertificateImportPipeline()
        XCTAssertNotNil(pipeline)
    }

    func testDefaultP12PasswordResolvesWithoutCrashing() {
        // Sourced from the host app's Info.plist (DEFAULT_P12_PASSWORD via
        // xcconfig); empty string when unset. Don't assert the value — it's
        // configuration, not code.
        _ = CertificateImportPipeline.defaultP12Password
    }

    // Note: Actual import tests would require test certificate files
}

// MARK: - TLS Configuration Tests

class TLSConfigurationTests: XCTestCase {

    func testTLSVersionConstants() {
        // Verify TLS version constants are accessible
        // TLS 1.2 = 0x0303, TLS 1.3 = 0x0304
        XCTAssertEqual(tls_protocol_version_t.TLSv12.rawValue, 0x0303)
        XCTAssertEqual(tls_protocol_version_t.TLSv13.rawValue, 0x0304)
    }

    func testLegacyTLSVersion() {
        // TLS 1.0 = 0x0301 (769 in decimal)
        let tls10 = tls_protocol_version_t(rawValue: 769)
        XCTAssertNotNil(tls10)
    }
}

// (CertificateSourceTests deleted — there is no CertificateSource enum in
// the app; certificate provenance is not modeled on TAKCertificate.)

// MARK: - Direct TCP Sender Tests

class DirectTCPSenderTests: XCTestCase {

    func testSenderInitialization() {
        let sender = DirectTCPSender()
        XCTAssertNotNil(sender)
        XCTAssertFalse(sender.isConnected)
    }

    func testSenderStatisticsInitialState() {
        let sender = DirectTCPSender()
        XCTAssertEqual(sender.bytesReceived, 0)
        XCTAssertEqual(sender.messagesReceived, 0)
    }

    func testSenderStatisticsReset() {
        let sender = DirectTCPSender()
        sender.resetStatistics()

        XCTAssertEqual(sender.bytesReceived, 0)
        XCTAssertEqual(sender.messagesReceived, 0)
    }

    func testSenderBufferOperations() {
        let sender = DirectTCPSender()

        let initialSize = sender.getReceiveBufferSize()
        XCTAssertEqual(initialSize, 0)

        sender.clearReceiveBuffer()
        let clearedSize = sender.getReceiveBufferSize()
        XCTAssertEqual(clearedSize, 0)
    }

    func testSendWithoutConnection() {
        let sender = DirectTCPSender()
        let result = sender.send(xml: "<test/>")

        XCTAssertFalse(result, "Send should fail when not connected")
    }
}

// MARK: - Connection Protocol Tests

class ConnectionProtocolTests: XCTestCase {

    func testTCPProtocol() {
        let proto = ConnectionProtocol.tcp
        XCTAssertNotNil(proto)
    }

    func testUDPProtocol() {
        let proto = ConnectionProtocol.udp
        XCTAssertNotNil(proto)
    }

    func testTLSProtocol() {
        let proto = ConnectionProtocol.tls
        XCTAssertNotNil(proto)
    }

    func testProtocolsAreDifferent() {
        XCTAssertNotEqual(ConnectionProtocol.tcp, ConnectionProtocol.udp)
        XCTAssertNotEqual(ConnectionProtocol.tcp, ConnectionProtocol.tls)
        XCTAssertNotEqual(ConnectionProtocol.udp, ConnectionProtocol.tls)
    }
}

// MARK: - Truststores

/// A truststore is a .p12 with certificates and no private key. iOS accepts one and returns
/// nothing from it, so the app reads the certificates itself.
final class TruststoreImportTests: XCTestCase {

    private let label = "truststore-import-tests"
    private let otherLabel = "truststore-import-tests-other"
    private let password = CertificateFixtures.password

    override func setUp() { super.setUp(); forget() }
    override func tearDown() { forget(); super.tearDown() }

    private func forget() {
        CertificateFixtures.removeFromKeychain()
        for name in [label, otherLabel] { EnrolledCAChain.remove(caName: name) }
    }

    private func der(_ certificates: [SecCertificate]?) -> [Data] {
        (certificates ?? []).map { SecCertificateCopyData($0) as Data }
    }

    private var user: Data { der(CertificateFixtures.certificateChain)[0] }
    private var ca: Data { der(CertificateFixtures.certificateChain)[1] }

    func testEveryEncryptionIsRead() {
        for (name, file) in [("3DES", CertificateFixtures.truststoreP12), ("RC2-40", CertificateFixtures.truststoreRC2P12),
                             ("keytool", CertificateFixtures.truststoreKeytoolP12)] {
            XCTAssertEqual(der(PKCS12CertificateReader.certificates(in: file, password: password)), [ca], name)
        }
        XCTAssertEqual(der(PKCS12CertificateReader.certificates(in: CertificateFixtures.truststoreTwoCertificatesP12,
                                                                password: password)), [ca, user], "AES-256")
    }

    func testAFileWithAPrivateKeyIsNotATruststore() {
        XCTAssertNil(PKCS12CertificateReader.certificates(in: CertificateFixtures.userP12, password: password))
    }

    func testDamagedFilesAreRefused() {
        let file = CertificateFixtures.truststoreRC2P12
        for length in stride(from: 0, to: file.count - 60, by: 7) {
            XCTAssertNil(PKCS12CertificateReader.certificates(in: file.prefix(length), password: password))
        }
        for index in 0..<80 {  // the headers, where a wrong length does the most harm
            var damaged = file
            damaged[index] ^= 0xff
            _ = PKCS12CertificateReader.certificates(in: damaged, password: password)
        }
        XCTAssertNil(PKCS12CertificateReader.certificates(in: file, password: "wrong"))
    }

    func testTheWrongPasswordIsReported() {
        XCTAssertThrowsError(try CertificateImportPipeline.parsePKCS12(CertificateFixtures.truststoreRC2P12, password: "wrong")) {
            guard case CertificateImportError.invalidPassword = $0 else { return XCTFail("\($0)") }
        }
    }

    func testAnImportedTruststoreIsLoadedByName() async throws {
        let result = try await CertificateImportPipeline().importCertificate(
            CertificateFixtures.truststoreRC2P12, password: password, label: label)
        XCTAssertNil(result.identity)
        XCTAssertEqual(der(DirectTCPSender.loadCACertificates(name: label)), [ca])
    }

    func testEveryCertificateOfATruststoreIsLoaded() async throws {
        _ = try await CertificateImportPipeline().importCertificate(
            CertificateFixtures.truststoreTwoCertificatesP12, password: password, label: label)
        XCTAssertEqual(Set(der(DirectTCPSender.loadCACertificates(name: label))), [ca, user])
    }

    /// The keychain holds a certificate once, under the first server's label.
    func testTwoServersCanTrustTheSameCA() async throws {
        for name in [label, otherLabel] {
            _ = try await CertificateImportPipeline().importCertificate(
                CertificateFixtures.truststoreRC2P12, password: password, label: name)
        }
        XCTAssertEqual(der(DirectTCPSender.loadCACertificates(name: label)), [ca])
        XCTAssertEqual(der(DirectTCPSender.loadCACertificates(name: otherLabel)), [ca])
    }

    func testANewTruststoreReplacesTheOldOneOfThatName() async throws {
        let pipeline = CertificateImportPipeline()
        _ = try await pipeline.importCertificate(CertificateFixtures.truststoreTwoCertificatesP12, password: password, label: label)
        _ = try await pipeline.importCertificate(CertificateFixtures.truststoreRC2P12, password: password, label: label)
        XCTAssertEqual(der(DirectTCPSender.loadCACertificates(name: label)), [ca])
    }

    /// The replacement's certificate is already in the keychain under another server's label,
    /// so nothing is stored under this one, and a search by label finds the old leftovers.
    func testAReplacedTruststoreIsNotTrustedWhenItsReplacementIsStoredUnderAnotherName() async throws {
        let pipeline = CertificateImportPipeline()
        _ = try await pipeline.importCertificate(CertificateFixtures.truststoreRC2P12, password: password, label: otherLabel)
        let leftover: [String: Any] = [kSecClass as String: kSecClassCertificate,
                                       kSecValueRef as String: CertificateFixtures.certificateChain[0],
                                       kSecAttrLabel as String: "\(label)-1"]
        XCTAssertEqual(SecItemAdd(leftover as CFDictionary, nil), errSecSuccess)

        _ = try await pipeline.importCertificate(CertificateFixtures.truststoreRC2P12, password: password, label: label)

        XCTAssertEqual(der(DirectTCPSender.loadCACertificates(name: label)), [ca])
    }
}

// MARK: - Truststores in data packages

/// Many TAK servers name their truststore file the same. One server's package must not change
/// what another server trusts, nor remove its client certificate.
@MainActor
final class PackagedTruststoreTests: XCTestCase {

    private let file = "truststore-package-tests"

    override func setUp() async throws { forget() }
    override func tearDown() async throws {
        for server in ServerManager.shared.servers where server.host.hasSuffix(".package-tests.invalid") {
            ServerManager.shared.deleteServer(server)
        }
        forget()
    }

    private func forget() {
        CertificateFixtures.removeFromKeychain()
        EnrolledCAChain.remove(caName: file)
    }

    private func server(_ host: String, client: String? = nil, ca: String? = nil) -> TAKServer {
        TAKServer(name: host, host: "\(host).package-tests.invalid", port: 8089, protocolType: "ssl", useTLS: true,
                  enabled: false, certificateName: client, caCertificateName: ca)
    }

    private func resolve(saved: [TAKServer], packaged: [TAKServer]) -> String? {
        PackagedTruststoreName.resolve(file, saved: saved, packaged: packaged, newSuffix: { "new" })
    }

    func testAFreeNameIsKept() {
        XCTAssertEqual(resolve(saved: [server("a", ca: "other")], packaged: [server("b", ca: file)]), file)
        XCTAssertEqual(resolve(saved: [], packaged: []), file)
    }

    func testAnotherServersNameIsNotReused() {
        XCTAssertEqual(resolve(saved: [server("a", ca: file)], packaged: [server("b", ca: file)]), "\(file)~new")
    }

    func testANewPackageForTheSameServerReplacesItsTruststore() {
        XCTAssertEqual(resolve(saved: [server("a", ca: file)], packaged: [server("a", ca: file)]), file)
        XCTAssertEqual(resolve(saved: [server("a", ca: file), server("b", ca: "\(file)~old")],
                               packaged: [server("b", ca: file)]), "\(file)~old")
    }

    func testATruststoreWithoutAServerCannotReplaceOne() {
        XCTAssertNil(resolve(saved: [server("a", ca: file)], packaged: []))
        XCTAssertNil(resolve(saved: [server("a", ca: file)], packaged: [server("b", ca: "other")]))
    }

    func testAClientCertificatesNameIsNeverTaken() {
        XCTAssertNil(resolve(saved: [server("a", client: file)], packaged: []))
        XCTAssertEqual(resolve(saved: [server("a", client: file)], packaged: [server("a", ca: file)]), "\(file)~new")
    }

    private func importPackage(_ entries: [(name: String, data: Data)]) async throws -> DataPackageImportManager {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).zip")
        try TestZip.archive(entries).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let manager = DataPackageImportManager()
        try await manager.importPackage(from: url) { _ in }
        return manager
    }

    private func preferences(host: String, truststore: String) -> Data {
        Data("""
            <preferences><preference version="1" name="cot_streams">
            <entry key="description0" class="class java.lang.String">\(host)</entry>
            <entry key="connectString0" class="class java.lang.String">\(host).package-tests.invalid:8089:ssl</entry>
            <entry key="caLocation" class="class java.lang.String">cert/\(truststore).p12</entry>
            <entry key="caPassword" class="class java.lang.String">\(CertificateFixtures.password)</entry>
            </preference></preferences>
            """.utf8)
    }

    private func trusted(_ name: String?) -> [Data] {
        (name.flatMap { DirectTCPSender.loadCACertificates(name: $0) } ?? []).map { SecCertificateCopyData($0) as Data }
    }

    func testImportingASecondServerLeavesTheFirstOnesTrustAlone() async throws {
        let certificates = CertificateFixtures.certificateChain.map { SecCertificateCopyData($0) as Data }
        let first = server("first", ca: file)
        ServerManager.shared.addServer(first)
        EnrolledCAChain.save([certificates[0]], caName: file)

        // A new server, with a truststore file of the same name.
        let entry = ("cert/\(file).p12", CertificateFixtures.truststoreP12)
        _ = try await importPackage([("server.pref", preferences(host: "second", truststore: file)), entry])

        XCTAssertEqual(trusted(file), [certificates[0]], "the first server's truststore was replaced")
        let second = try XCTUnwrap(ServerManager.shared.servers.first { $0.host == "second.package-tests.invalid" })
        XCTAssertNotEqual(second.caCertificateName, file)
        XCTAssertEqual(trusted(second.caCertificateName), [certificates[1]])

        // A file that the package's own server does not use.
        let manager = try await importPackage([("server.pref", preferences(host: "third", truststore: "other")), entry])
        XCTAssertEqual(trusted(file), [certificates[0]], "a truststore no server asked for replaced one")
        XCTAssertEqual(manager.recentImports.first?.itemsImported, 1, "the server only")
        XCTAssertTrue(manager.successMessage.contains(file), "the import does not say what it left out")
    }
}
