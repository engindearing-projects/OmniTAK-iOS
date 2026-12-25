//
//  PKCS12CertificateReader.swift
//  OmniTAKMobile
//
//  Reads the certificates of a .p12 that holds no private key: a truststore.
//  SecPKCS12Import accepts such a file and its password and then returns no
//  items, because it only reports certificates that belong to a key. The
//  truststore every TAK Server hands out is one of these.
//
//  The caller has already had SecPKCS12Import check the password, and with it
//  the file's integrity. This only decrypts and unpacks (RFC 7292). Anything
//  unexpected in the file makes it return nil.
//

import CommonCrypto
import Foundation
import Security

enum PKCS12CertificateReader {

    /// The certificates in the file, in order. Nil when it cannot be read, has
    /// no certificate, or holds a private key: that is not a truststore.
    static func certificates(in data: Data, password: String) -> [SecCertificate]? {
        guard let found = try? read([UInt8](data), password: password), !found.isEmpty else { return nil }
        return found
    }

    private struct Unreadable: Error {}

    // MARK: Object identifiers (encoded)

    private enum OID {
        static let data: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x01]
        static let encryptedData: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, 0x06]
        /// Followed by the bag's number: 1 key, 2 encrypted key, 3 certificate.
        static let bag: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x0c, 0x0a, 0x01]
        static let x509: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x16, 0x01]
        /// Followed by the scheme's number: 3 is 3DES, 5 RC2-128, 6 RC2-40.
        static let pkcs12PBE: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x0c, 0x01]
        static let pbes2: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x05, 0x0d]
        static let pbkdf2: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x05, 0x0c]
        /// Followed by the hash's number: 7 SHA-1, 9 SHA-256, 10 SHA-384, 11 SHA-512.
        static let hmac: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x02]
        /// Followed by the mode's number: 2 is AES-128-CBC, 22 AES-192-CBC, 42 AES-256-CBC.
        static let aes: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01]
        static let tripleDES: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x03, 0x07]
    }

    // MARK: File structure

    private static func read(_ file: [UInt8], password: String) throws -> [SecCertificate] {
        var outer = DER(file[...])
        var pfx = try outer.enter(0x30)
        _ = try pfx.next(0x02)
        var authSafe = try pfx.enter(0x30)
        guard try authSafe.next(0x06) == OID.data[...] else { throw Unreadable() }
        var explicit = try authSafe.enter(0xa0)
        var safes = DER(try explicit.octets(0x04))

        var certificates: [SecCertificate] = []
        var list = try safes.enter(0x30)
        while !list.isAtEnd {
            var info = try list.enter(0x30)
            let type = try info.next(0x06)
            var content = try info.enter(0xa0)
            let bags: [UInt8]
            if type == OID.data[...] {
                bags = Array(try content.octets(0x04))
            } else if type == OID.encryptedData[...] {
                var encrypted = try content.enter(0x30)
                _ = try encrypted.next(0x02)
                var body = try encrypted.enter(0x30)
                _ = try body.next(0x06)
                var algorithm = try body.enter(0x30)
                bags = try decrypt(Array(try body.octets(0x80)), algorithm: &algorithm, password: password)
            } else {
                throw Unreadable()
            }
            var contents = DER(bags[...])
            try collect(from: &contents, into: &certificates)
        }
        return certificates
    }

    private static func collect(from contents: inout DER, into certificates: inout [SecCertificate]) throws {
        var bags = try contents.enter(0x30)
        while !bags.isAtEnd {
            var bag = try bags.enter(0x30)
            let type = try bag.next(0x06)
            guard type.dropLast() == OID.bag[...], let kind = type.last else { throw Unreadable() }
            switch kind {
            case 1, 2:
                throw Unreadable()  // a private key
            case 3:
                var value = try bag.enter(0xa0)
                var entry = try value.enter(0x30)
                guard try entry.next(0x06) == OID.x509[...] else { continue }
                var wrapped = try entry.enter(0xa0)
                let der = Data(try wrapped.octets(0x04))
                guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw Unreadable() }
                certificates.append(certificate)
            default:
                continue
            }
        }
    }

    // MARK: Decryption

    private static func decrypt(_ bytes: [UInt8], algorithm: inout DER, password: String) throws -> [UInt8] {
        let scheme = try algorithm.next(0x06)
        var parameters = try algorithm.enter(0x30)

        if scheme.dropLast() == OID.pkcs12PBE[...] {
            let salt = Array(try parameters.next(0x04))
            let rounds = try parameters.rounds()
            let cipher: CCAlgorithm
            let keyLength: Int
            switch scheme.last {
            case 3: (cipher, keyLength) = (CCAlgorithm(kCCAlgorithm3DES), kCCKeySize3DES)
            case 5: (cipher, keyLength) = (CCAlgorithm(kCCAlgorithmRC2), 16)
            case 6: (cipher, keyLength) = (CCAlgorithm(kCCAlgorithmRC2), 5)
            default: throw Unreadable()
            }
            let key = pkcs12Key(purpose: 1, length: keyLength, password: password, salt: salt, rounds: rounds)
            let iv = pkcs12Key(purpose: 2, length: 8, password: password, salt: salt, rounds: rounds)
            return try crypt(bytes, cipher: cipher, key: key, iv: iv)
        }

        guard scheme == OID.pbes2[...] else { throw Unreadable() }
        var derivation = try parameters.enter(0x30)
        guard try derivation.next(0x06) == OID.pbkdf2[...] else { throw Unreadable() }
        var pbkdf2 = try derivation.enter(0x30)
        let salt = Array(try pbkdf2.next(0x04))
        let rounds = try pbkdf2.rounds()
        if pbkdf2.peek == 0x02 { _ = try pbkdf2.next(0x02) }  // key length, which the cipher settles
        var hash = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
        if pbkdf2.peek == 0x30 {
            var prf = try pbkdf2.enter(0x30)
            let name = try prf.next(0x06)
            guard name.dropLast() == OID.hmac[...] else { throw Unreadable() }
            switch name.last {
            case 7: hash = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
            case 9: hash = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
            case 10: hash = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA384)
            case 11: hash = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
            default: throw Unreadable()
            }
        }

        var encryption = try parameters.enter(0x30)
        let name = try encryption.next(0x06)
        let iv = Array(try encryption.next(0x04))
        let cipher: CCAlgorithm
        let keyLength: Int
        if name == OID.tripleDES[...] {
            (cipher, keyLength) = (CCAlgorithm(kCCAlgorithm3DES), kCCKeySize3DES)
        } else if name.dropLast() == OID.aes[...] {
            cipher = CCAlgorithm(kCCAlgorithmAES)
            switch name.last {
            case 2: keyLength = kCCKeySizeAES128
            case 22: keyLength = kCCKeySizeAES192
            case 42: keyLength = kCCKeySizeAES256
            default: throw Unreadable()
            }
        } else {
            throw Unreadable()
        }

        let secret = Array(password.utf8).map { CChar(bitPattern: $0) }
        var key = [UInt8](repeating: 0, count: keyLength)
        guard CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), secret, secret.count, salt, salt.count,
                                   hash, rounds, &key, keyLength) == kCCSuccess else { throw Unreadable() }
        return try crypt(bytes, cipher: cipher, key: key, iv: iv)
    }

    private static func crypt(_ bytes: [UInt8], cipher: CCAlgorithm, key: [UInt8], iv: [UInt8]) throws -> [UInt8] {
        let block = cipher == CCAlgorithm(kCCAlgorithmAES) ? kCCBlockSizeAES128 : 8
        guard iv.count == block else { throw Unreadable() }
        var out = [UInt8](repeating: 0, count: bytes.count + block)
        let capacity = out.count
        var written = 0
        guard CCCrypt(CCOperation(kCCDecrypt), cipher, CCOptions(kCCOptionPKCS7Padding), key, key.count, iv,
                      bytes, bytes.count, &out, capacity, &written) == kCCSuccess else { throw Unreadable() }
        return Array(out.prefix(written))
    }

    /// The key derivation of RFC 7292 appendix B.2, with SHA-1.
    private static func pkcs12Key(purpose: UInt8, length: Int, password: String, salt: [UInt8], rounds: UInt32) -> [UInt8] {
        let block = 64
        // UTF-16, big-endian, ending in a zero character.
        var secret: [UInt8] = []
        for unit in Array(password.utf16) + [0] {
            secret.append(UInt8(unit >> 8))
            secret.append(UInt8(unit & 0xff))
        }
        func filled(_ bytes: [UInt8]) -> [UInt8] {
            guard !bytes.isEmpty else { return [] }
            return (0..<((bytes.count + block - 1) / block * block)).map { bytes[$0 % bytes.count] }
        }
        var input = filled(salt) + filled(secret)
        let diversifier = [UInt8](repeating: purpose, count: block)
        var key: [UInt8] = []
        while key.count < length {
            var digest = sha1(diversifier + input)
            for _ in 1..<rounds { digest = sha1(digest) }
            key += digest
            // Each block of the input grows by the digest, repeated to a block, plus one.
            for start in stride(from: 0, to: input.count, by: block) {
                var carry = 1
                for offset in stride(from: block - 1, through: 0, by: -1) {
                    carry += Int(input[start + offset]) + Int(digest[offset % digest.count])
                    input[start + offset] = UInt8(carry & 0xff)
                    carry >>= 8
                }
            }
        }
        return Array(key.prefix(length))
    }

    private static func sha1(_ bytes: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CC_SHA1(bytes, CC_LONG(bytes.count), &digest)
        return digest
    }

    // MARK: DER

    /// Walks DER elements. Every read is checked against what is left.
    private struct DER {
        private var rest: ArraySlice<UInt8>

        init(_ bytes: ArraySlice<UInt8>) { rest = bytes }

        var isAtEnd: Bool { rest.isEmpty }
        var peek: UInt8? { rest.first }

        /// The content of the next element, which must have this tag.
        mutating func next(_ tag: UInt8) throws -> ArraySlice<UInt8> {
            guard rest.popFirst() == tag, let first = rest.popFirst() else { throw Unreadable() }
            var length = Int(first)
            if first >= 0x80 {
                let count = Int(first & 0x7f)
                guard (1...4).contains(count), rest.count >= count else { throw Unreadable() }
                length = rest.prefix(count).reduce(0) { $0 << 8 | Int($1) }
                rest = rest.dropFirst(count)
            }
            guard length <= rest.count else { throw Unreadable() }
            defer { rest = rest.dropFirst(length) }
            return rest.prefix(length)
        }

        mutating func enter(_ tag: UInt8) throws -> DER { DER(try next(tag)) }

        /// A byte string, whole or (with the "constructed" bit) in pieces.
        mutating func octets(_ tag: UInt8) throws -> ArraySlice<UInt8> {
            guard peek == tag | 0x20 else { return try next(tag) }
            var pieces = try enter(tag | 0x20)
            var joined: [UInt8] = []
            while !pieces.isAtEnd { joined += try pieces.next(0x04) }
            return joined[...]
        }

        /// An iteration count. Real files use thousands; the limit keeps a
        /// made-up one from hanging the import.
        mutating func rounds() throws -> UInt32 {
            let bytes = try next(0x02)
            guard (1...4).contains(bytes.count) else { throw Unreadable() }
            let value = bytes.reduce(0) { $0 << 8 | Int($1) }
            guard (1...5_000_000).contains(value) else { throw Unreadable() }
            return UInt32(value)
        }
    }
}
