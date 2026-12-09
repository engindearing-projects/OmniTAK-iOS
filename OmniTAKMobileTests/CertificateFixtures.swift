//
//  CertificateFixtures.swift
//  OmniTAKMobileTests
//
//  A throwaway client certificate and truststore for the certificate storage tests, and a
//  small ZIP writer to build data packages from them. The key pair was generated for these
//  tests and is used nowhere else: it gives access to nothing.
//

import Foundation
import Security
@testable import OmniTAK

enum CertificateFixtures {
    /// The password of both .p12 files.
    static let password = "fixture-pass"

    /// A client certificate with its private key (CN=omnitak-test-user), PKCS#12.
    static let userP12 = Data(base64Encoded: [
        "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",
        "GN4msgICCAA=",
    ].joined())!

    /// A truststore: the test CA's certificate and no key, PKCS#12.
    static let truststoreP12 = Data(base64Encoded: [
        "MIIDvAIBAzCCA4IGCSqGSIb3DQEHAaCCA3MEggNvMIIDazCCA2cGCSqGSIb3DQEHBqCCA1gwggNUAgEAMIIDTQYJKoZIhvcN",
        "AQcBMBwGCiqGSIb3DQEMAQMwDgQI4Ek7TvZTP9wCAggAgIIDIK5K4p58KSvu6EjXyI6DCMBH90YlVALpDA4fEQepd+v9+FDo",
        "Lef2JbZBd2rC9mvtKnW+h3m0+S6TOQSkkz5L3CiFJYOHfaLIgnisiBZjGenbAMUH1vfWZDdO6Fa/OBEaZL0Wfph/ZzwITfJg",
        "+DS+BTyni4fid/z8n6waeQFH+i/8zvs9ChraCI93Lo67Emzin8ltq7nB9UknoLyeGNh3nt32iMI4H1l0Y437hHmjGxc6//XW",
        "tuC6PtxxHo81RDVrq6XjCQ80oaW7fDf3cvXJYic655Rbfc58our2sV3EjzTIwnuYjjWWk2XgoiJB2Ul8TIZNTAwIzyA2erHY",
        "L2cUCuvupnoguCFydUh37Oyae84JoMjRhUlJzYVEWQDOHQkvkGxPExeplzf6wtAG6Tt9HW09cTrO5K6BtWmyIwLEuAF7H8TV",
        "NNILHqNE6N/VEo2Di1/PS3aVWR/DWBX9AJNYlCtJwtkdC2puArbAsRDtzEmdIbdHIkweSzJONTIHYgeC9WG+vz48El1yHqZr",
        "feLzNtTe7TT5rTDJRVrPK+pyrQbpb0CXzVU/NWSqqkIDp92E993vtcFEGT4qNGpGYSBYk7PIEMZEARycUJ5sIgzrDmGC5Akb",
        "Ja9F3M2aJVUcY0omvFMXApI8uVZdpXPXvFXmn4RYMIBMpSswoDuztXBmm+rHvAB646YHDvowawc1ortTXFeF5vC+YF2eJWsm",
        "c53i4csPVhJH5kUnYPK9B9E5GHJ7MvArfgUlmv6Wh8tXigd3gqArlp5n113ONy4Q+hEkY3nUpu8VbTyURe35ZviQuvlMNILS",
        "64YzihD5UfV2QFgpMU0Dbf/TAV8t7x2zhtZJI58fHfun/vbvx/m4MyP2DUyODVyUDxGXSOeds3YswafK0BE2MWtQiXPA8gsl",
        "37l0RrAFxqnN5MOKc+TggLoR/g25asxOZGJk7qEh7PMmHQ1pUmpCjRtjdkKm1v5VkUiijaISEhuDbmk4yQ8abaAK9DbycLbZ",
        "cungpHm+sWVeSdk/HyT4LMSbzKBCZU0PsqsjM9mfY2bBufAcjngat1H+q1hSMDEwITAJBgUrDgMCGgUABBTQrAE9pdfpEXlU",
        "auQe9aUD+d8lswQI3b/edrDKgxgCAggA",
    ].joined())!

    /// A TAK preference file as a connection package carries it: one server, and the passwords
    /// of the two certificate files in plain text.
    static let serverPref = Data("""
        <?xml version='1.0' encoding='ASCII' standalone='yes'?>
        <preferences>
          <preference version="1" name="cot_streams">
            <entry key="count" class="class java.lang.Integer">1</entry>
            <entry key="description0" class="class java.lang.String">Storage test server</entry>
            <entry key="connectString0" class="class java.lang.String">127.0.0.1:8089:ssl</entry>
          </preference>
          <preference version="1" name="com.atakmap.app_preferences">
            <entry key="caLocation" class="class java.lang.String">cert/truststore.p12</entry>
            <entry key="caPassword" class="class java.lang.String">\(password)</entry>
            <entry key="clientPassword" class="class java.lang.String">\(password)</entry>
            <entry key="certificateLocation" class="class java.lang.String">cert/user.p12</entry>
          </preference>
        </preferences>
        """.utf8)

    /// A one-placemark overlay.
    static let overlayKML = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2"><Document><name>fixture</name>
        <Placemark><name>P</name><Point><coordinates>-117.4,47.6,0</coordinates></Point></Placemark>
        </Document></kml>
        """.utf8)
}

extension CertificateFixtures {
    /// The client certificate and the CA certificate inside `userP12`, in that order.
    static var certificateChain: [SecCertificate] {
        let items = (try? CertificateImportPipeline.parsePKCS12(userP12, password: password)) ?? []
        return (items.first?[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
    }

    /// Removes the fixture's certificates and private key from the keychain, under whatever
    /// label a test or an earlier run left them. The keychain holds one certificate and one
    /// key once, so a copy left behind would make the next "store under this label" a
    /// duplicate that keeps the old label.
    static func removeFromKeychain() {
        for certificate in certificateChain {
            SecItemDelete([kSecClass as String: kSecClassCertificate,
                           kSecValueRef as String: certificate] as CFDictionary)
        }
        guard let identity = CertificateImportPipeline.parseIdentity(userP12, password: password) else { return }
        var key: SecKey?
        SecIdentityCopyPrivateKey(identity, &key)
        if let key, let attributes = SecKeyCopyAttributes(key) as? [String: Any],
           let keyHash = attributes[kSecAttrApplicationLabel as String] as? Data {
            SecItemDelete([kSecClass as String: kSecClassKey,
                           kSecAttrApplicationLabel as String: keyHash] as CFDictionary)
        }
    }
}

/// Writes a ZIP archive with stored (uncompressed) entries, which is all the app's reader
/// needs to be given.
enum TestZip {
    static func archive(_ entries: [(name: String, data: Data)]) -> Data {
        var body = Data()
        var directory = Data()
        for entry in entries {
            let name = Data(entry.name.utf8)
            let checksum = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let offset = UInt32(body.count)

            // Local file header.
            body.append(le(UInt32(0x04034b50)))
            body.append(le(UInt16(20)))             // version needed
            body.append(le(UInt16(0)))              // flags
            body.append(le(UInt16(0)))              // method: stored
            body.append(le(UInt16(0)))              // time
            body.append(le(UInt16(0)))              // date
            body.append(le(checksum))
            body.append(le(size))                   // compressed size
            body.append(le(size))                   // uncompressed size
            body.append(le(UInt16(name.count)))
            body.append(le(UInt16(0)))              // extra field length
            body.append(name)
            body.append(entry.data)

            // Central directory header.
            directory.append(le(UInt32(0x02014b50)))
            directory.append(le(UInt16(20)))        // version made by
            directory.append(le(UInt16(20)))        // version needed
            directory.append(le(UInt16(0)))         // flags
            directory.append(le(UInt16(0)))         // method: stored
            directory.append(le(UInt16(0)))         // time
            directory.append(le(UInt16(0)))         // date
            directory.append(le(checksum))
            directory.append(le(size))
            directory.append(le(size))
            directory.append(le(UInt16(name.count)))
            directory.append(le(UInt16(0)))         // extra field length
            directory.append(le(UInt16(0)))         // comment length
            directory.append(le(UInt16(0)))         // disk number
            directory.append(le(UInt16(0)))         // internal attributes
            directory.append(le(UInt32(0)))         // external attributes
            directory.append(le(offset))
            directory.append(name)
        }

        let directoryOffset = UInt32(body.count)
        body.append(directory)

        // End of central directory.
        body.append(le(UInt32(0x06054b50)))
        body.append(le(UInt16(0)))                  // this disk
        body.append(le(UInt16(0)))                  // disk with the directory
        body.append(le(UInt16(entries.count)))
        body.append(le(UInt16(entries.count)))
        body.append(le(UInt32(directory.count)))
        body.append(le(directoryOffset))
        body.append(le(UInt16(0)))                  // comment length
        return body
    }

    private static func le<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
            }
        }
        return ~crc
    }
}
