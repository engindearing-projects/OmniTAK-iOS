//
//  CertificateManager.swift
//  OmniTAKMobile
//
//  Certificate storage and management using iOS Keychain
//  Handles .p12 certificates, client authentication, and secure storage
//

import Foundation
import Security

// MARK: - Certificate Models

struct TAKCertificate: Codable, Identifiable {
    let id: UUID
    let name: String
    let serverURL: String
    let username: String
    let createdDate: Date
    let expiryDate: Date?
    let issuer: String?
    let isValid: Bool

    var displayName: String {
        "\(name) (\(username))"
    }

    var isExpired: Bool {
        guard let expiry = expiryDate else { return false }
        return expiry < Date()
    }
}

struct CertificateEnrollmentRequest {
    let serverURL: String
    let username: String
    let password: String
    let deviceID: String
}

struct CertificateEnrollmentResponse: Codable {
    let certificate: Data  // .p12 certificate data
    let password: String   // Certificate password
    let serverHost: String
    let serverPort: Int
    let serverProtocol: String
    let caCertificate: Data?  // Optional CA certificate
}

/// What the certificate store holds under a name.
enum StoredCertificateState: Equatable {
    /// Saved, and it can be loaded now.
    case loadable
    /// Saved, but the keychain will not hand it over now. With the phone locked that is the
    /// answer for a certificate an earlier build saved.
    case unreadable
    /// Not saved, or listed with nothing usable behind it: the keychain items are gone, or
    /// the saved password does not open the saved .p12.
    case absent
}

// MARK: - Certificate Manager

class CertificateManager: ObservableObject {

    static let shared = CertificateManager()

    @Published var certificates: [TAKCertificate] = []
    @Published var isLoading = false
    @Published var error: String?

    /// The keychain service every stored certificate and password is filed under.
    static let keychainService = "com.omnitak.mobile.certificates"
    private var keychainService: String { Self.keychainService }
    private let certificatesKey = "tak_certificates_list"

    private init() {
        loadCertificates()
    }

    // MARK: - Certificate Storage

    /// Save certificate to Keychain
    func saveCertificate(
        name: String,
        serverURL: String,
        username: String,
        p12Data: Data,
        password: String
    ) throws {

        // Validate P12 certificate
        guard let identity = try? extractIdentity(from: p12Data, password: password) else {
            throw CertificateError.invalidCertificate
        }

        // A record of this name with nothing behind it in the keychain (a phone restored from a
        // backup that did not carry the keychain) would be found first and fail to load.
        for listed in certificates where listed.name == name && storedState(of: listed.id) == .absent {
            deleteCertificate(id: listed.id)
        }

        let certificateID = UUID()

        // Extract certificate details
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)

        var expiry: Date?
        var issuer: String?

        if let cert = certificate {
            expiry = getCertificateExpiry(cert)
            issuer = getCertificateIssuer(cert)
        }

        // Store P12 data in Keychain
        let p12Key = "cert_p12_\(certificateID.uuidString)"
        try saveToKeychain(key: p12Key, data: p12Data)

        // Store password in Keychain
        let passwordKey = "cert_password_\(certificateID.uuidString)"
        try saveToKeychain(key: passwordKey, data: password.data(using: .utf8)!)

        // Create certificate record
        let takCert = TAKCertificate(
            id: certificateID,
            name: name,
            serverURL: serverURL,
            username: username,
            createdDate: Date(),
            expiryDate: expiry,
            issuer: issuer,
            isValid: true
        )

        certificates.append(takCert)
        saveCertificatesList()

        print("✅ Certificate saved: \(name) for \(username)")
    }

    /// Load certificate from Keychain
    func loadCertificate(id: UUID) throws -> (p12Data: Data, password: String) {
        let p12Key = "cert_p12_\(id.uuidString)"
        let passwordKey = "cert_password_\(id.uuidString)"

        guard let p12Data = loadFromKeychain(key: p12Key),
              let passwordData = loadFromKeychain(key: passwordKey),
              let password = String(data: passwordData, encoding: .utf8) else {
            throw CertificateError.certificateNotFound
        }

        return (p12Data, password)
    }

    /// Delete certificate from Keychain
    func deleteCertificate(id: UUID) {
        let p12Key = "cert_p12_\(id.uuidString)"
        let passwordKey = "cert_password_\(id.uuidString)"

        deleteFromKeychain(key: p12Key)
        deleteFromKeychain(key: passwordKey)

        certificates.removeAll { $0.id == id }
        saveCertificatesList()

        print("🗑️ Certificate deleted: \(id)")
    }

    /// Get SecIdentity for authentication
    func getIdentity(for certificateID: UUID) throws -> SecIdentity {
        let (p12Data, password) = try loadCertificate(id: certificateID)

        guard let identity = try? extractIdentity(from: p12Data, password: password) else {
            throw CertificateError.invalidCertificate
        }

        return identity
    }

    // MARK: - Keychain Operations

    private func saveToKeychain(key: String, data: Data) throws {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: key
        ]
        var query = item
        query[kSecValueData as String] = data
        // Readable after the first unlock, as the certificates of the other enrollment paths
        // are: a link that drops is dialed again with the phone locked (#157).
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

        // Delete existing item first, whatever protection it was saved with
        SecItemDelete(item as CFDictionary)

        let status = SecItemAdd(query as CFDictionary, nil)

        guard status == errSecSuccess else {
            throw CertificateError.keychainError("Failed to save: \(status)")
        }
    }

    private func loadFromKeychain(key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess else { return nil }

        return result as? Data
    }

    /// Certificates saved by earlier builds could be read only with the phone unlocked. This
    /// gives every saved certificate the protection new ones are saved with: readable after
    /// the first unlock. It needs the items to be readable now, so with the phone locked it
    /// changes nothing. It returns whether every listed certificate has that protection now,
    /// and is safe to call again.
    @discardableResult
    func makeStoredItemsReadableAfterFirstUnlock() -> Bool {
        // Every certificate is attempted, so one that fails does not hold back the rest.
        certificates.map { makeReadableAfterFirstUnlock($0.id) }.allSatisfy { $0 }
    }

    /// The same for the one certificate a connection would load under that name. False when
    /// there is none, or when its items could not be given the protection just now.
    func makeCertificateReadableAfterFirstUnlock(named name: String) -> Bool {
        guard let saved = certificates.first(where: { $0.name == name }) else { return false }
        return makeReadableAfterFirstUnlock(saved.id)
    }

    private func makeReadableAfterFirstUnlock(_ id: UUID) -> Bool {
        let wanted = kSecAttrAccessibleAfterFirstUnlock as String
        let accounts = Self.keychainAccounts(of: id)
        for account in accounts where protection(of: account) != wanted {
            let item: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: account
            ]
            SecItemUpdate(item as CFDictionary, [kSecAttrAccessible as String: wanted] as CFDictionary)
        }
        // Believe what the keychain says afterwards, not the status of the change.
        return accounts.allSatisfy { protection(of: $0) == wanted }
    }

    /// The protection class of one stored item, nil when it is missing or cannot be read now.
    private func protection(of account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any] else { return nil }
        return attributes[kSecAttrAccessible as String] as? String
    }

    /// The two keychain items behind a saved certificate: its .p12 and its password.
    static func keychainAccounts(of id: UUID) -> [String] {
        ["cert_p12_\(id.uuidString)", "cert_password_\(id.uuidString)"]
    }

    /// What is stored under a certificate name: the record a connection would load.
    func storedState(ofCertificateNamed name: String) -> StoredCertificateState {
        guard let saved = certificates.first(where: { $0.name == name }) else { return .absent }
        return storedState(of: saved.id)
    }

    private func storedState(of id: UUID) -> StoredCertificateState {
        let statuses = Self.keychainAccounts(of: id).map(keychainStatus(key:))
        if statuses.contains(errSecItemNotFound) { return .absent }
        guard statuses.allSatisfy({ $0 == errSecSuccess }) else { return .unreadable }
        // Both items are there and readable. They also have to open, as a connection would
        // open them: a .p12 that its saved password no longer opens is as good as absent.
        return (try? getIdentity(for: id)) != nil ? .loadable : .absent
    }

    private func keychainStatus(key: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true
        ]
        var result: AnyObject?
        return SecItemCopyMatching(query as CFDictionary, &result)
    }

    private func deleteFromKeychain(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: key
        ]

        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Certificate List Persistence

    /// Reload certificates from storage - called after external changes
    func loadCertificates() {
        if let data = UserDefaults.standard.data(forKey: certificatesKey),
           let decoded = try? JSONDecoder().decode([TAKCertificate].self, from: data) {
            certificates = decoded
        }
    }

    private func saveCertificatesList() {
        if let encoded = try? JSONEncoder().encode(certificates) {
            UserDefaults.standard.set(encoded, forKey: certificatesKey)
        }
    }

    // MARK: - Certificate Parsing

    private func extractIdentity(from p12Data: Data, password: String) throws -> SecIdentity? {
        // Single SecPKCS12Import owner: CertificateImportPipeline
        return CertificateImportPipeline.parseIdentity(p12Data, password: password)
    }

    private func getCertificateExpiry(_ certificate: SecCertificate) -> Date? {
        // On iOS, we need to parse the certificate data directly using DER/ASN.1 parsing
        guard let data = SecCertificateCopyData(certificate) as Data? else {
            return nil
        }

        // Parse DER-encoded certificate to extract notAfter date
        // X.509 structure: Certificate -> TBSCertificate -> Validity -> notAfter

        var offset = 0

        // Skip the outer SEQUENCE tag and length
        guard data.count > offset, data[offset] == 0x30 else { return nil }
        offset += 1
        let (_, lengthSize) = parseDERLength(data, offset: offset)
        offset += lengthSize

        // Skip the inner TBSCertificate SEQUENCE tag and length
        guard data.count > offset, data[offset] == 0x30 else { return nil }
        offset += 1
        let (_, tbsLengthSize) = parseDERLength(data, offset: offset)
        offset += tbsLengthSize

        // Skip version (optional, tagged [0])
        if data.count > offset && data[offset] == 0xA0 {
            offset += 1
            let (versionLength, versionLengthSize) = parseDERLength(data, offset: offset)
            offset += versionLengthSize + versionLength
        }

        // Skip serial number (INTEGER)
        if data.count > offset && data[offset] == 0x02 {
            offset += 1
            let (serialLength, serialLengthSize) = parseDERLength(data, offset: offset)
            offset += serialLengthSize + serialLength
        }

        // Skip signature algorithm (SEQUENCE)
        if data.count > offset && data[offset] == 0x30 {
            offset += 1
            let (sigLength, sigLengthSize) = parseDERLength(data, offset: offset)
            offset += sigLengthSize + sigLength
        }

        // Skip issuer (SEQUENCE)
        if data.count > offset && data[offset] == 0x30 {
            offset += 1
            let (issuerLength, issuerLengthSize) = parseDERLength(data, offset: offset)
            offset += issuerLengthSize + issuerLength
        }

        // Now we should be at Validity (SEQUENCE)
        guard data.count > offset && data[offset] == 0x30 else { return nil }
        offset += 1
        let (_, validityLengthSize) = parseDERLength(data, offset: offset)
        offset += validityLengthSize

        // Skip notBefore (UTCTime 0x17 or GeneralizedTime 0x18)
        if data.count > offset && (data[offset] == 0x17 || data[offset] == 0x18) {
            let _ = data[offset]
            offset += 1
            let (notBeforeLength, notBeforeLengthSize) = parseDERLength(data, offset: offset)
            offset += notBeforeLengthSize + notBeforeLength

            // Now we're at notAfter
            guard data.count > offset && (data[offset] == 0x17 || data[offset] == 0x18) else {
                return nil
            }
            let notAfterType = data[offset]
            offset += 1
            let (notAfterLength, notAfterLengthSize) = parseDERLength(data, offset: offset)
            offset += notAfterLengthSize

            // Extract the date string
            guard offset + notAfterLength <= data.count else { return nil }
            let dateData = data[offset..<(offset + notAfterLength)]
            guard let dateString = String(data: dateData, encoding: .ascii) else { return nil }

            // Parse the date string
            return parseASN1Date(dateString, type: notAfterType)
        }

        return nil
    }

    private func parseDERLength(_ data: Data, offset: Int) -> (length: Int, size: Int) {
        guard offset < data.count else { return (0, 0) }

        let firstByte = data[offset]

        if firstByte & 0x80 == 0 {
            // Short form: length is in the first byte
            return (Int(firstByte), 1)
        } else {
            // Long form: first byte tells us how many bytes encode the length
            let numLengthBytes = Int(firstByte & 0x7F)
            guard offset + numLengthBytes < data.count else { return (0, 0) }

            var length = 0
            for i in 1...numLengthBytes {
                length = (length << 8) | Int(data[offset + i])
            }
            return (length, numLengthBytes + 1)
        }
    }

    private func parseASN1Date(_ dateString: String, type: UInt8) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        if type == 0x17 {
            // UTCTime: YYMMDDhhmmssZ or YYMMDDhhmmss+hhmm
            if dateString.hasSuffix("Z") {
                formatter.dateFormat = "yyMMddHHmmss'Z'"
            } else {
                formatter.dateFormat = "yyMMddHHmmssZ"
            }
        } else if type == 0x18 {
            // GeneralizedTime: YYYYMMDDhhmmssZ
            if dateString.hasSuffix("Z") {
                formatter.dateFormat = "yyyyMMddHHmmss'Z'"
            } else {
                formatter.dateFormat = "yyyyMMddHHmmssZ"
            }
        }

        return formatter.date(from: dateString)
    }

    private func getCertificateIssuer(_ certificate: SecCertificate) -> String? {
        // Use the subject summary as the issuer name
        // This is the most reliable iOS-compatible method
        return SecCertificateCopySubjectSummary(certificate) as String?
    }

    // MARK: - Import from File

    func importCertificate(from url: URL, password: String, name: String, serverURL: String, username: String) throws {
        guard url.startAccessingSecurityScopedResource() else {
            throw CertificateError.fileAccessDenied
        }

        defer {
            url.stopAccessingSecurityScopedResource()
        }

        let data = try Data(contentsOf: url)

        try saveCertificate(
            name: name,
            serverURL: serverURL,
            username: username,
            p12Data: data,
            password: password
        )
    }
}

// MARK: - Errors

enum CertificateError: Error, LocalizedError {
    case invalidCertificate
    case certificateNotFound
    case certificateExpired
    case keychainError(String)
    case fileAccessDenied
    case networkError(String)
    case authenticationFailed
    case invalidServerResponse

    var errorDescription: String? {
        switch self {
        case .invalidCertificate:
            return "Invalid or corrupted certificate"
        case .certificateNotFound:
            return "Certificate not found in storage"
        case .certificateExpired:
            return "Certificate has expired"
        case .keychainError(let message):
            return "Keychain error: \(message)"
        case .fileAccessDenied:
            return "Unable to access certificate file"
        case .networkError(let message):
            return "Network error: \(message)"
        case .authenticationFailed:
            return "Authentication failed - check username and password"
        case .invalidServerResponse:
            return "Invalid response from server"
        }
    }
}
