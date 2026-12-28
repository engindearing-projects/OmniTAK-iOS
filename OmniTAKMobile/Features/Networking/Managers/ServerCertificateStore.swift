//
//  ServerCertificateStore.swift
//  OmniTAKMobile
//
//  What the keychain holds for a saved server's certificates, and removing it when the
//  server is deleted. A server names its client certificate and its truststore; each way of
//  setting a server up (CSR enrollment, a data package, the certificate enrollment screen)
//  stores them differently, and all of it is removed here.
//

import Foundation
import Security

protocol ServerCertificateStore: AnyObject {
    /// Removes everything stored for the client certificate of that name.
    func removeClientCertificate(named name: String)
    /// Removes everything stored for the truststore of that name. `namesInUse` are the
    /// certificate and truststore names the servers that are left use: what is stored under
    /// one of those is theirs and stays.
    func removeTruststore(named name: String, keeping namesInUse: Set<String>)
}

enum ServerCertificateRemoval {
    /// The certificate names a deleted server used that no remaining server uses. Two servers
    /// can share one: CSR enrollment names the certificate after the host, so two ports of
    /// one host have the same.
    ///
    /// Both kinds of name are labels in the one keychain, so a name a remaining server uses
    /// in either role is in use.
    static func unused(after deleted: TAKServer, remaining: [TAKServer]) -> (clientCertificate: String?, truststore: String?) {
        let inUse = namesInUse(by: remaining)
        func free(_ candidate: String?) -> String? {
            guard let candidate = name(candidate), !inUse.contains(candidate) else { return nil }
            return candidate
        }
        return (free(deleted.certificateName), free(deleted.caCertificateName))
    }

    /// The certificate and truststore names those servers use.
    static func namesInUse(by servers: [TAKServer]) -> Set<String> {
        Set(servers.flatMap { [$0.certificateName, $0.caCertificateName] }.compactMap(name))
    }

    /// A certificate name as a server record gives it: nil when it is missing or blank.
    private static func name(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return raw
    }

    /// Whether a keychain label is one a truststore of that name was stored under: the name
    /// itself for its first certificate, and the name with a number for the rest ("name-1";
    /// CSR enrollment numbers from "name-0").
    static func isLabel(_ label: String, ofTruststore name: String) -> Bool {
        if label == name { return true }
        guard label.hasPrefix(name + "-") else { return false }
        let number = label.dropFirst(name.count + 1)
        return !number.isEmpty && number.allSatisfy(\.isASCIIDigit)
    }

    /// The keychain labels to remove for a truststore of that name, out of the labels the
    /// keychain holds: its own (see `isLabel`), except one that is the name of a certificate
    /// or truststore a remaining server uses. "ca-2" reads as the third certificate of "ca"
    /// and is also what another server's truststore named "ca-2" is stored under. That one is
    /// the other server's, and it stays.
    static func labels(ofTruststore name: String, among labels: Set<String>, keeping namesInUse: Set<String>) -> [String] {
        labels.filter { isLabel($0, ofTruststore: name) && !namesInUse.contains($0) }.sorted()
    }
}

/// The name a data package's truststore is stored under. Packages name the file, and many TAK
/// servers use the same one ("truststore-root"), so a package must not replace what another
/// server trusts, or its client certificate.
enum PackagedTruststoreName {
    /// - Parameters:
    ///   - name: the truststore's file name without the extension.
    ///   - saved: the servers saved before this package.
    ///   - packaged: the servers this package sets up.
    /// - Returns: `name` when it is free, or used only by the servers the package is for; a
    ///   name of its own when another server uses it; nil when no server in the package names
    ///   this truststore, so storing it could only affect another server.
    static func resolve(_ name: String, saved: [TAKServer], packaged: [TAKServer],
                        newSuffix: () -> String = { String(UUID().uuidString.prefix(8)) }) -> String? {
        let users = saved.filter { $0.certificateName == name || $0.caCertificateName == name }
        let isTheirs = users.allSatisfy { user in
            user.certificateName != name && packaged.contains { $0.matchesEndpoint(of: user) }
        }
        if isTheirs { return name }

        let wanting = packaged.filter { $0.caCertificateName == name }
        guard !wanting.isEmpty else { return nil }

        // The same package again: the name its server was given the first time. "~" keeps it
        // apart from the numbered names (see ServerCertificateRemoval.isLabel).
        let earlier = saved.first { user in
            user.caCertificateName?.hasPrefix(name + "~") == true && wanting.contains { $0.matchesEndpoint(of: user) }
        }
        return earlier?.caCertificateName ?? "\(name)~\(newSuffix())"
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// The keychain, and the notes the enrollment paths keep in the preferences beside it.
final class KeychainServerCertificateStore: ServerCertificateStore {
    static let shared = KeychainServerCertificateStore()

    func removeClientCertificate(named name: String) {
        // The certificate enrollment screen: a .p12 and its password in the certificate store.
        for saved in CertificateManager.shared.certificates where saved.name == name {
            CertificateManager.shared.deleteCertificate(id: saved.id)
        }

        // CSR enrollment and data package import: an identity under the name. The private key
        // of a CSR enrollment carries the name as its tag and its label.
        for itemClass in [kSecClassIdentity, kSecClassCertificate, kSecClassKey] {
            SecItemDelete([
                kSecClass as String: itemClass,
                kSecAttrLabel as String: name
            ] as CFDictionary)
        }
        SecItemDelete([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(name.utf8)
        ] as CFDictionary)

        // What CSR enrollment noted about it in the preferences.
        for key in ["csr_key_tag_\(name)", "csr_cert_data_\(name)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        // A copy an earlier build left in Documents, when the launch cleanup has not got to it.
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let folder = CertificateStorageMigration.certificatesFolder(in: documents)
            for file in ["\(name).p12", "\(name)-ca.p12"] where ContainedPath.isSingleName(file) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(file))
            }
        }
    }

    func removeTruststore(named name: String, keeping namesInUse: Set<String>) {
        // Every certificate stored under the name. Another server that trusts the same CA does
        // not lose it: the keychain holds a certificate once, under the first server's label,
        // and every later server reads its own chain from EnrolledCAChain.
        let query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let certificates = result as? [[String: Any]] {
            let labels = Set(certificates.compactMap { $0[kSecAttrLabel as String] as? String })
            for label in ServerCertificateRemoval.labels(ofTruststore: name, among: labels, keeping: namesInUse) {
                SecItemDelete([
                    kSecClass as String: kSecClassCertificate,
                    kSecAttrLabel as String: label
                ] as CFDictionary)
            }
        }

        EnrolledCAChain.remove(caName: name)
    }
}
