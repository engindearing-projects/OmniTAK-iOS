//
//  CSREnrollmentService.swift
//  OmniTAKMobile
//
//  CSR-based certificate enrollment with TAK servers
//  Implements standard TAK enrollment flow: CSR generation → submission → certificate storage
//

import Foundation
import Security
import os

// MARK: - Enrollment Errors

enum CSREnrollmentError: LocalizedError {
    case invalidServerURL
    case networkError(Error)
    case authenticationFailed
    case serverError(Int, String)
    case invalidResponse(String)
    case certificateStorageFailed(String)
    case configurationError(String)

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "Invalid server URL"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .authenticationFailed:
            return "Authentication failed - check username and password"
        case .serverError(let code, let message):
            return "Server error (\(code)): \(message)"
        case .invalidResponse(let details):
            return "Invalid server response: \(details)"
        case .certificateStorageFailed(let details):
            return "Failed to store certificate: \(details)"
        case .configurationError(let details):
            return "Configuration error: \(details)"
        }
    }
}

// MARK: - Server Address Parsing

/// The pieces of a user-typed TAK server address.
///
/// The Address field (and the QR / deep-link `host=` parameter) is free text:
/// a bare hostname, or a full endpoint when the server sits behind a reverse
/// proxy — `http://192.168.1.10:8446`, `https://tak.example.com/tak`,
/// `tak.example.com:443`, `[fd00::10]:8446`. This is the one parser for that
/// text, shared by every entry point, so the enrollment request and the
/// saved streaming host can never disagree about what the host is (#138: the
/// request used the parsed host while the saved server kept the raw string,
/// and the stream then dialled a "host" named `http://192.168.1.10:8446`).
struct TAKServerAddress: Equatable {
    /// Scheme as typed, lowercased ("http", "https"). nil when none was typed.
    let scheme: String?
    /// True when the text contained a "://" delimiter, even with an empty scheme.
    let hadSchemeDelimiter: Bool
    /// The bare host: no scheme, port, path prefix, or IPv6 brackets.
    let host: String
    /// The port as typed, if any.
    let port: Int?
    /// The path prefix as typed ("/tak"), "" when none, without a trailing slash.
    let basePath: String

    init(parsing text: String) {
        var raw = text.trimmingCharacters(in: .whitespaces)

        var parsedScheme: String?
        var delimiter = false
        if let schemeRange = raw.range(of: "://") {
            delimiter = true
            let typed = String(raw[..<schemeRange.lowerBound]).lowercased()
            if !typed.isEmpty { parsedScheme = typed }
            raw = String(raw[schemeRange.upperBound...])
        }

        var path = ""
        if let slash = raw.firstIndex(of: "/") {
            path = String(raw[slash...])
            while path.hasSuffix("/") { path.removeLast() }
            raw = String(raw[..<slash])
        }

        var parsedPort: Int?
        if raw.hasPrefix("["), let close = raw.firstIndex(of: "]") {
            // Bracketed IPv6 literal: "[fd00::10]" or "[fd00::10]:8446".
            let tail = raw[raw.index(after: close)...]
            if tail.hasPrefix(":"), let p = Int(tail.dropFirst()) { parsedPort = p }
            raw = String(raw[raw.index(after: raw.startIndex)..<close])
        } else if let colon = raw.lastIndex(of: ":"),
                  raw.firstIndex(of: ":") == colon,
                  let p = Int(raw[raw.index(after: colon)...]) {
            // "host:port" (exactly one colon). Two or more colons without
            // brackets is a bare IPv6 literal such as "fd00::10", which
            // carries no port — splitting on its last colon would mangle it.
            parsedPort = p
            raw = String(raw[..<colon])
        }

        scheme = parsedScheme
        hadSchemeDelimiter = delimiter
        host = raw
        port = parsedPort
        basePath = path
    }

    /// The streaming target for an address typed into the plain-TCP form:
    /// the bare host, and the port from the address when it carries one
    /// (the user typed it right there), else `fallbackPort`.
    static func streamingTarget(from text: String, fallbackPort: UInt16) -> (host: String, port: UInt16) {
        let address = TAKServerAddress(parsing: text)
        return (address.host, address.port.flatMap { UInt16(exactly: $0) } ?? fallbackPort)
    }
}

// MARK: - Enrolled CA Chain

/// The CA chain an enrollment returned, kept per server alias outside the
/// keychain.
///
/// The keychain identifies a certificate by issuer and serial number, not by
/// label. A CA that is already stored under one server's label therefore
/// cannot be added again under another: `SecItemAdd` answers
/// `errSecDuplicateItem` and no item ever carries the new "\(alias)-ca-N"
/// label. The stream then finds no anchor for that server, falls back to
/// system trust, rejects the private TAK CA and stays on "Connecting". That
/// is every second enrollment against the same server, including a
/// re-enrollment after #138 saved an unusable host the first time.
///
/// CA certificates are public, so the DER chain goes to UserDefaults and
/// `DirectTCPSender.loadCACertificates` reads it when the keychain has no
/// certificate for the name.
enum EnrolledCAChain {
    private static func key(_ caName: String) -> String { "csr_ca_chain_\(caName)" }

    /// - Parameter caName: the server's `caCertificateName` ("\(alias)-ca").
    static func save(_ chain: [Data], caName: String, defaults: UserDefaults = .standard) {
        defaults.set(chain, forKey: key(caName))
    }

    static func load(caName: String, defaults: UserDefaults = .standard) -> [SecCertificate]? {
        guard let chain = defaults.array(forKey: key(caName)) as? [Data] else { return nil }
        let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        return certificates.isEmpty ? nil : certificates
    }

    /// Forgets the chain of a server that has been deleted.
    static func remove(caName: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(caName))
    }
}

// MARK: - Enrollment Configuration

struct CSREnrollmentConfiguration {
    let serverHost: String
    let serverPort: Int                 // CoT streaming port
    let enrollmentPort: Int             // API/enrollment port (usually 8446)
    let username: String
    let password: String
    let useSSL: Bool
    let trustSelfSignedCerts: Bool      // When false, use system CA validation (for Let's Encrypt, etc.)
    /// The Marti/Mission REST port (#126) the link or the form gave, nil when it gave none.
    /// It is not part of the enrollment request: `enrollWithCSR` hands it to
    /// `ServerManager.adoptEnrolledServer`, which saves it on the server record.
    var secureAPIPort: UInt16? = nil

    // Paths (TAK standard endpoints)
    let configPath: String = "/Marti/api/tls/config"
    let csrPath: String = "/Marti/api/tls/signClient/v2"

    // Client info for CSR submission
    let clientUid: String = UUID().uuidString
    let clientVersion: String = "OmniTAK-1.0"

    /// Parsed view of [serverHost], which may be a bare hostname or a
    /// full endpoint when the TAK server sits behind a reverse proxy:
    ///   "tak.example.com"             → templated with enrollmentPort
    ///   "tak.example.com:8446"        → explicit port wins
    ///   "https://tak.example.com"     → scheme default port (443), no :port
    ///   "https://tak.example.com/tak" → path prefix preserved
    ///
    /// Rule: if the host string carries an explicit "://" scheme the
    /// user is describing a complete endpoint (the proxy case) — honour
    /// the port they typed, or the scheme default when they typed none,
    /// and ignore the separate enrollmentPort field. A bare hostname
    /// keeps the prior behaviour of templating in enrollmentPort.
    private var endpoint: (scheme: String, host: String, port: Int?, basePath: String) {
        let address = TAKServerAddress(parsing: serverHost)
        let scheme = address.scheme ?? (useSSL ? "https" : "http")

        // Port precedence:
        //  - an explicit port in the host string always wins
        //  - host carried a scheme but no port → nil (scheme default,
        //    omitted from the URL — some reverse proxies 404 on :443)
        //  - bare hostname → fall back to the enrollmentPort field
        let resolvedPort: Int?
        if let explicitPort = address.port {
            resolvedPort = explicitPort
        } else if address.hadSchemeDelimiter {
            resolvedPort = nil
        } else {
            resolvedPort = enrollmentPort
        }

        return (scheme, address.host, resolvedPort, address.basePath)
    }

    /// The bare hostname parsed out of [serverHost] — scheme, port, path
    /// prefix and IPv6 brackets removed. This is what the streaming socket
    /// must dial, so it is what gets saved as `TAKServer.host` (#138).
    var parsedHost: String { endpoint.host }

    var baseURL: String {
        let ep = endpoint
        // An IPv6 literal needs its brackets back inside a URL.
        let hostSegment = ep.host.contains(":") ? "[\(ep.host)]" : ep.host
        let portSegment = ep.port.map { ":\($0)" } ?? ""
        return "\(ep.scheme)://\(hostSegment)\(portSegment)\(ep.basePath)"
    }

    /// Keychain label shared by the client identity, its private key tag and
    /// the "-ca" chain that a NEW enrollment creates. Derived from the parsed
    /// host, so it never embeds a scheme, port or path. For a bare hostname it
    /// is exactly what earlier builds produced, and servers enrolled before
    /// this was parsed carry their own `certificateName`, which is the only
    /// thing the stream and the keychain loaders look up.
    var certificateAlias: String { "omnitak-cert-\(parsedHost)" }

    /// `serverPort` as the port the saved server record stores. A link or a form
    /// can say any number (`port=70000`), and `UInt16(_:)` traps on one that is
    /// not a port, so one that is not is a configuration error, like the other
    /// settings `enrollWithCSR` refuses before it sends anything (#177).
    func validatedStreamingPort() throws -> UInt16 {
        guard let port = TAKPort.validated(serverPort) else {
            throw CSREnrollmentError.configurationError(
                "Invalid streaming port\n\n\(TAKPort.rejection(serverPort))\n\n" +
                "Common TAK streaming ports: 8089 (TLS), 8087 (TCP)"
            )
        }
        return port
    }

    /// The server record saved after a successful enrollment. Built from the
    /// PARSED host, never the raw field text (#138). Throws for a streaming port
    /// that is not a port, instead of trapping (#177).
    func makeServer() throws -> TAKServer {
        let alias = certificateAlias
        let streamingPort = try validatedStreamingPort()
        return TAKServer(
            id: UUID(),
            name: "TAK Server (\(parsedHost))",
            host: parsedHost,
            port: streamingPort,
            protocolType: useSSL ? "ssl" : "tcp",
            useTLS: useSSL,
            isDefault: false,
            certificateName: alias,
            certificatePassword: "omnitak",  // Password for CSR-enrolled certificates
            // Pin the stream to the CA chain we just enrolled against. The CA
            // certs were stored under "\(alias)-ca-N". We use the
            // "-ca" suffix (NOT the alias itself) because the client
            // cert is stored under the bare alias label —
            // loadCACertificates' exact-match would otherwise return the client
            // cert as the anchor and reject every server. The "-ca" name has no
            // exact match, so the loader's prefix fallback collects the real
            // "-ca-0/-ca-1" CA certs and the handshake validates the server.
            caCertificateName: "\(alias)-ca"
        )
    }

    var configURL: URL? {
        URL(string: "\(baseURL)\(configPath)")
    }

    var csrURL: URL? {
        // TAKAware includes clientUid and version as query params
        let escapedUid = clientUid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? clientUid
        let escapedVersion = clientVersion.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? clientVersion
        return URL(string: "\(baseURL)\(csrPath)?clientUid=\(escapedUid)&version=\(escapedVersion)")
    }
}

// MARK: - CA Configuration (from server)

struct CAConfiguration {
    var organizationNames: [String] = []
    var organizationalUnitNames: [String] = []
    var countryNames: [String] = []
    var domainComponents: [String] = []
}

// MARK: - Enrollment Response

struct EnrollmentResponse {
    let signedCertificate: Data         // DER-encoded signed certificate
    let trustChain: [Data]              // DER-encoded CA certificates
    let privateKeyTag: String           // Tag to retrieve private key from keychain
}

// MARK: - CA Config XML Parsing

/// Collects `<nameEntry>` name/value pairs from a TAK `/Marti/api/tls/config`
/// document, independent of attribute order or case (issue #102).
private final class NameEntryXMLCollector: NSObject, XMLParserDelegate {
    /// (name, value) pairs in document order.
    private(set) var entries: [(name: String, value: String)] = []

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        guard elementName.caseInsensitiveCompare("nameEntry") == .orderedSame else { return }
        // XML attribute names are case-sensitive per spec and TAK emits lowercase
        // `name`/`value`; match case-insensitively to be forgiving of variants.
        let name = attributeDict.first { $0.key.caseInsensitiveCompare("name") == .orderedSame }?.value
        let value = attributeDict.first { $0.key.caseInsensitiveCompare("value") == .orderedSame }?.value
        if let name = name, let value = value {
            entries.append((name: name, value: value))
        }
    }
}

// MARK: - CSR Enrollment Service

class CSREnrollmentService {

    private let csrGenerator = CSRGenerator()

    init() {}

    /// Create URLSession with appropriate certificate trust settings.
    /// Enrollment bootstraps the truststore, so accepting the untrusted
    /// server cert is an explicit, flagged choice here; otherwise system
    /// CA validation applies (Let's Encrypt etc.).
    private func createURLSession(trustSelfSigned: Bool) -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60

        return URLSession(
            configuration: configuration,
            delegate: TAKTLSSessionDelegate(trustMode: trustSelfSigned ? .acceptUntrusted : .system),
            delegateQueue: nil
        )
    }

    // MARK: - Main Enrollment Method

    /// Enroll with TAK server using CSR-based authentication
    ///
    /// On success the certificate is in the keychain and the server is saved, active and
    /// dialed once: `ServerManager.adoptEnrolledServer` adds a new endpoint, or merges the
    /// enrollment into the record already saved for it and dials that record again with the
    /// new certificate (#156). Callers dial nothing themselves.
    /// - Parameter config: Enrollment configuration with server and credentials
    /// - Returns: the server record as it is saved now. For an endpoint that was already
    ///   saved this is the saved record (its own id and name), not a new one.
    func enrollWithCSR(config: CSREnrollmentConfiguration) async throws -> TAKServer {
        Logger.authEnrollment.info("Starting CSR enrollment for user: \(config.username, privacy: .private)")
        Logger.authEnrollment.debug("Trust self-signed certs: \(config.trustSelfSignedCerts, privacy: .public)")

        // The streaming port is saved on the server record once the certificate is
        // stored, and the record cannot be built from a number that is not a port.
        // Refuse it now, before any request is made or anything is stored (#177).
        _ = try config.validatedStreamingPort()

        // Create URLSession with appropriate certificate trust settings
        let urlSession = createURLSession(trustSelfSigned: config.trustSelfSignedCerts)

        // Validate configuration before attempting enrollment
        let validator = ServerValidator.shared
        let validation = validator.validateServerConfig(
            host: config.serverHost,
            port: config.enrollmentPort,
            useTLS: config.useSSL,
            isEnrollment: true,
            username: config.username,
            password: config.password
        )

        if !validation.isValid {
            if let issue = validation.primaryIssue {
                let formatted = ErrorMessageFormatter.format(issue: issue)
                let errorMsg = "\(formatted.title)\n\n\(formatted.message)\n\n\(formatted.steps)"
                throw CSREnrollmentError.configurationError(errorMsg)
            }
        }

        // Step 1: Get CA configuration from server (provides DN components)
        Logger.authEnrollment.info("Fetching CA configuration from server")
        let caConfig = try await fetchCAConfiguration(config: config, session: urlSession)
        Logger.authEnrollment.info("CA configuration retrieved")

        // TAKaware approach: Use consistent label for both private key and certificate
        // This allows iOS to automatically create the SecIdentity
        let certificateAlias = config.certificateAlias

        // Step 2: Generate CSR with DN from server
        // Use certificate alias as the key tag so they match
        Logger.authEnrollment.info("Generating CSR")
        let csrResult = try csrGenerator.generateCSR(
            username: config.username,
            caConfig: caConfig,
            keyTag: certificateAlias  // Use same label as certificate
        )
        Logger.authEnrollment.info("CSR generated successfully")

        // Step 3: Submit CSR to server
        Logger.authEnrollment.info("Submitting CSR to server")
        let enrollmentResponse = try await submitCSR(
            csrBase64: csrResult.csrBase64,
            config: config,
            session: urlSession
        )
        Logger.authEnrollment.info("Received signed certificate from server")

        // Step 4: Store signed certificate with private key
        // Use the same certificateAlias that was used for the key tag
        print("[CSREnroll] Storing certificate and creating identity...")
        try storeCertificateIdentity(
            response: enrollmentResponse,
            privateKeyTag: csrResult.privateKeyTag,
            certificateAlias: certificateAlias
        )
        print("[CSREnroll] Certificate identity stored successfully")

        // Step 5: Create server configuration. The saved host is the PARSED
        // host (no scheme/port/path), so the stream dials a real hostname (#138).
        let serverInstance = try config.makeServer()

        // Save it and leave exactly one live link to it (#156). Must be on the main
        // thread: it changes @Published properties and dials.
        let adoption = await MainActor.run {
            ServerManager.shared.adoptEnrolledServer(serverInstance, apiPort: config.secureAPIPort)
        }

        print("[CSREnroll] Enrollment completed successfully (\(adoption.isNew ? "new server" : "saved server updated"))")
        return adoption.server
    }

    // MARK: - CA Configuration Retrieval

    private func fetchCAConfiguration(config: CSREnrollmentConfiguration, session urlSession: URLSession) async throws -> CAConfiguration {
        guard let url = config.configURL else {
            throw CSREnrollmentError.invalidServerURL
        }

        let authHeader = generateAuthHeader(config: config)
        print("[CSREnroll] Request URL: \(url.absoluteString)")
        print("[CSREnroll] Auth header: \(authHeader)")
        print("[CSREnroll] Username: '\(config.username)' Password length: \(config.password.count)")

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await urlSession.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw CSREnrollmentError.invalidResponse("Not an HTTP response")
            }

            print("[CSREnroll] Config response status: \(httpResponse.statusCode)")

            guard (200...299).contains(httpResponse.statusCode) else {
                // Use ServerValidator to analyze the error response
                let validator = ServerValidator.shared
                let issue = validator.analyzeErrorResponse(
                    statusCode: httpResponse.statusCode,
                    data: data,
                    context: .enrollment
                )

                let formatted = ErrorMessageFormatter.format(issue: issue)
                let errorMsg = "\(formatted.title)\n\n\(formatted.message)\n\n\(formatted.steps)"
                throw CSREnrollmentError.serverError(httpResponse.statusCode, errorMsg)
            }

            // Parse XML configuration (TAK servers return XML from /Marti/api/tls/config)
            return parseCAConfigXML(data: data)

        } catch let error as CSREnrollmentError {
            throw error
        } catch let error as NSError {
            // Check for SSL certificate errors
            if error.domain == NSURLErrorDomain {
                switch error.code {
                case NSURLErrorSecureConnectionFailed,
                     NSURLErrorServerCertificateHasBadDate,
                     NSURLErrorServerCertificateUntrusted,
                     NSURLErrorServerCertificateHasUnknownRoot,
                     NSURLErrorServerCertificateNotYetValid,
                     NSURLErrorClientCertificateRejected:
                    // SSL certificate issue - provide helpful guidance
                    let sslMessage = """
                    SSL Certificate Error

                    The server's certificate could not be verified.

                    If your server uses Let's Encrypt or another trusted CA:
                    • Go to Advanced Options
                    • DISABLE "Trust Self-Signed Certificates"
                    • Try connecting again

                    If your server uses a self-signed certificate:
                    • Ensure "Trust Self-Signed Certificates" is ENABLED
                    • Verify the certificate is valid and not expired
                    """
                    throw CSREnrollmentError.configurationError(sslMessage)

                case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost:
                    throw CSREnrollmentError.configurationError("Cannot connect to server. Check the hostname and port, and verify the server is online.")

                case NSURLErrorTimedOut:
                    throw CSREnrollmentError.configurationError("Connection timed out. The server may be slow or unreachable.")

                default:
                    throw CSREnrollmentError.networkError(error)
                }
            }
            throw CSREnrollmentError.networkError(error)
        }
    }

    /// Parse CA configuration XML response from `/Marti/api/tls/config`.
    ///
    /// Uses an event-driven `XMLParser` rather than a positional regex: TAK
    /// servers do not guarantee attribute order, so `<nameEntry value="TAK"
    /// name="O"/>` is just as valid as `<nameEntry name="O" value="TAK"/>` and
    /// both must parse identically (issue #102). Non-`nameEntry` elements and
    /// extra attributes (e.g. `certificateConfig validityDays="…"`) are ignored.
    ///
    /// `internal` (not `private`) so unit tests can exercise it directly.
    func parseCAConfigXML(data: Data) -> CAConfiguration {
        print("[CSREnroll] Parsing CA config XML...")

        let collector = NameEntryXMLCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        guard parser.parse() else {
            print("[CSREnroll] Warning: Could not parse config response as XML: "
                  + (parser.parserError?.localizedDescription ?? "unknown error"))
            return CAConfiguration()
        }

        var caConfig = CAConfiguration()
        for entry in collector.entries {
            let name = entry.name.uppercased()
            switch name {
            case "O":
                caConfig.organizationNames.append(entry.value)
                print("[CSREnroll] Found O: \(entry.value)")
            case "OU":
                caConfig.organizationalUnitNames.append(entry.value)
                print("[CSREnroll] Found OU: \(entry.value)")
            case "C":
                caConfig.countryNames.append(entry.value)
                print("[CSREnroll] Found C: \(entry.value)")
            case "DC":
                caConfig.domainComponents.append(entry.value)
                print("[CSREnroll] Found DC: \(entry.value)")
            default:
                print("[CSREnroll] Ignoring nameEntry: \(name)=\(entry.value)")
            }
        }

        return caConfig
    }

    // MARK: - CSR Submission

    private func submitCSR(
        csrBase64: String,
        config: CSREnrollmentConfiguration,
        session urlSession: URLSession
    ) async throws -> EnrollmentResponse {
        guard let url = config.csrURL else {
            throw CSREnrollmentError.invalidServerURL
        }

        // TAKAware sends raw base64-encoded CSR as body (not JSON wrapped)
        // Content-Type: text/plain; charset=utf-8
        guard let bodyData = csrBase64.data(using: .utf8) else {
            throw CSREnrollmentError.invalidResponse("Failed to encode CSR as UTF-8")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(generateAuthHeader(config: config), forHTTPHeaderField: "Authorization")
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData

        print("[CSREnroll] Submitting CSR to \(url.absoluteString)")

        do {
            let (data, response) = try await urlSession.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw CSREnrollmentError.invalidResponse("Not an HTTP response")
            }

            print("[CSREnroll] CSR submission response status: \(httpResponse.statusCode)")

            guard (200...299).contains(httpResponse.statusCode) else {
                // Use ServerValidator to analyze the error response
                let validator = ServerValidator.shared
                let issue = validator.analyzeErrorResponse(
                    statusCode: httpResponse.statusCode,
                    data: data,
                    context: .enrollment
                )

                let formatted = ErrorMessageFormatter.format(issue: issue)
                let errorMsg = "\(formatted.title)\n\n\(formatted.message)\n\n\(formatted.steps)"
                throw CSREnrollmentError.serverError(httpResponse.statusCode, errorMsg)
            }

            // Parse response
            return try parseEnrollmentResponse(data: data)

        } catch let error as CSREnrollmentError {
            throw error
        } catch let error as NSError {
            // Check for SSL certificate errors
            if error.domain == NSURLErrorDomain {
                switch error.code {
                case NSURLErrorSecureConnectionFailed,
                     NSURLErrorServerCertificateHasBadDate,
                     NSURLErrorServerCertificateUntrusted,
                     NSURLErrorServerCertificateHasUnknownRoot,
                     NSURLErrorServerCertificateNotYetValid,
                     NSURLErrorClientCertificateRejected:
                    let sslMessage = """
                    SSL Certificate Error

                    The server's certificate could not be verified.

                    If your server uses Let's Encrypt or another trusted CA:
                    • Go to Advanced Options
                    • DISABLE "Trust Self-Signed Certificates"
                    • Try connecting again

                    If your server uses a self-signed certificate:
                    • Ensure "Trust Self-Signed Certificates" is ENABLED
                    """
                    throw CSREnrollmentError.configurationError(sslMessage)

                default:
                    throw CSREnrollmentError.networkError(error)
                }
            }
            throw CSREnrollmentError.networkError(error)
        }
    }

    // MARK: - Response Parsing

    private func parseEnrollmentResponse(data: Data) throws -> EnrollmentResponse {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            let responseStr = String(data: data, encoding: .utf8) ?? "Unable to decode"
            throw CSREnrollmentError.invalidResponse("Invalid JSON response: \(responseStr)")
        }

        print("[CSREnroll] Parsing enrollment response...")

        // Extract signed certificate
        guard let signedCertPEM = json["signedCert"] else {
            throw CSREnrollmentError.invalidResponse("Missing 'signedCert' in response")
        }

        let signedCertDER = try pemToDER(signedCertPEM)
        print("[CSREnroll] Signed certificate parsed (\(signedCertDER.count) bytes)")

        // Extract CA trust chain (entries prefixed with "ca")
        var trustChain: [Data] = []
        let caEntries = json.filter { $0.key.starts(with: "ca") }.sorted { $0.key < $1.key }

        for (key, caPEM) in caEntries {
            do {
                let caDER = try pemToDER(caPEM)
                trustChain.append(caDER)
                print("[CSREnroll] CA certificate '\(key)' parsed (\(caDER.count) bytes)")
            } catch {
                print("[CSREnroll] Warning: Failed to parse CA cert '\(key)': \(error)")
            }
        }

        print("[CSREnroll] Parsed \(trustChain.count) CA certificates")

        // Create temporary key tag (will be replaced by actual private key tag)
        let privateKeyTag = "temp"

        return EnrollmentResponse(
            signedCertificate: signedCertDER,
            trustChain: trustChain,
            privateKeyTag: privateKeyTag
        )
    }

    // MARK: - Certificate Storage
    // Implementation follows TAKaware's approach for keychain identity creation

    private func storeCertificateIdentity(
        response: EnrollmentResponse,
        privateKeyTag: String,
        certificateAlias: String
    ) throws {
        // Verify the private key exists (it should have been created with the same label)
        guard csrGenerator.retrievePrivateKey(tag: privateKeyTag) != nil else {
            throw CSREnrollmentError.certificateStorageFailed("Failed to retrieve private key from keychain")
        }

        // Create SecCertificate from DER data
        guard let certificate = SecCertificateCreateWithData(nil, response.signedCertificate as CFData) else {
            throw CSREnrollmentError.certificateStorageFailed("Failed to create certificate from DER data")
        }

        // Clear existing certificates and identities (TAKaware approach)
        clearCertsAndIdentities(label: certificateAlias)

        print("[CSREnroll] Adding client certificate to keychain with label: \(certificateAlias)")

        // Add certificate to keychain with kSecReturnAttributes to get issuer/serial
        // This is exactly how TAKaware does it
        let addArgs: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrLabel as String: certificateAlias,
            kSecValueRef as String: certificate,
            kSecReturnAttributes as String: true
        ]

        var resultRef: AnyObject?
        let addStatus = SecItemAdd(addArgs as CFDictionary, &resultRef)

        guard addStatus == errSecSuccess, let certAttrs = resultRef as? [String: Any] else {
            throw CSREnrollmentError.certificateStorageFailed("Failed to add certificate to keychain: \(addStatus)")
        }

        print("[CSREnroll] Certificate added, attempting to create identity...")

        // Get issuer and serial number from certificate attributes
        // These are used to match the certificate with the private key
        guard let issuer = certAttrs[kSecAttrIssuer as String] as? Data,
              let serialNumber = certAttrs[kSecAttrSerialNumber as String] as? Data else {
            print("[CSREnroll] Warning: Could not retrieve issuer/serial from certificate attributes")
            print("[CSREnroll] Available attributes: \(certAttrs.keys)")

            // Store mapping for fallback retrieval
            UserDefaults.standard.set(privateKeyTag, forKey: "csr_key_tag_\(certificateAlias)")
            UserDefaults.standard.set(response.signedCertificate, forKey: "csr_cert_data_\(certificateAlias)")
            return  // Early return - identity will be found by certificate matching
        }

        print("[CSREnroll] Got issuer (\(issuer.count) bytes) and serial (\(serialNumber.count) bytes)")

        // Query for identity using issuer and serial number (TAKaware approach)
        // iOS automatically creates SecIdentity when cert + key have matching public keys
        // CRITICAL: Use kSecReturnPersistentRef to make iOS create a persistent identity
        let identityArgs: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrIssuer as String: issuer,
            kSecAttrSerialNumber as String: serialNumber,
            kSecReturnPersistentRef as String: true  // This is critical - makes identity persist
        ]

        var identityRef: CFTypeRef?
        let identityStatus = SecItemCopyMatching(identityArgs as CFDictionary, &identityRef)

        if identityStatus == errSecSuccess, let _ = identityRef as? Data {
            print("[CSREnroll] ✅ SecIdentity created with persistent reference!")

            // Verify by querying again with kSecReturnRef
            let verifyArgs: [String: Any] = [
                kSecClass as String: kSecClassIdentity,
                kSecAttrIssuer as String: issuer,
                kSecAttrSerialNumber as String: serialNumber,
                kSecReturnRef as String: true
            ]

            var verifyRef: CFTypeRef?
            let verifyStatus = SecItemCopyMatching(verifyArgs as CFDictionary, &verifyRef)

            if verifyStatus == errSecSuccess, verifyRef != nil {
                let identity = verifyRef as! SecIdentity
                var certRef: SecCertificate?
                var keyRef: SecKey?
                let certStatus = SecIdentityCopyCertificate(identity, &certRef)
                let keyStatus = SecIdentityCopyPrivateKey(identity, &keyRef)

                if certStatus == errSecSuccess && keyStatus == errSecSuccess {
                    print("[CSREnroll] ✅ Identity validated: certificate and private key accessible")
                } else {
                    print("[CSREnroll] ⚠️ Identity incomplete - cert status: \(certStatus), key status: \(keyStatus)")
                }
            }
        } else {
            print("[CSREnroll] ⚠️ Identity not found (status: \(identityStatus))")
            print("[CSREnroll] Reason: iOS did not automatically link cert with key")
            print("[CSREnroll] This usually means:")
            print("[CSREnroll]   1. Certificate and private key have different labels")
            print("[CSREnroll]   2. Public key in cert doesn't match private key")
            print("[CSREnroll]   3. Certificate was not stored with proper attributes")

            // Add explicit validation to help diagnose
            validateCertificateKeyPairing(certificateAlias: certificateAlias, privateKeyTag: privateKeyTag)
        }

        // Store mapping for TAKService lookup
        UserDefaults.standard.set(privateKeyTag, forKey: "csr_key_tag_\(certificateAlias)")
        UserDefaults.standard.set(response.signedCertificate, forKey: "csr_cert_data_\(certificateAlias)")

        print("[CSREnroll] Stored certificate mapping: \(certificateAlias) -> \(privateKeyTag)")

        // Store CA trust chain
        for (index, caData) in response.trustChain.enumerated() {
            if let caCert = SecCertificateCreateWithData(nil, caData as CFData) {
                let caQuery: [String: Any] = [
                    kSecClass as String: kSecClassCertificate,
                    kSecValueRef as String: caCert,
                    kSecAttrLabel as String: "\(certificateAlias)-ca-\(index)",
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                ]

                SecItemDelete(caQuery as CFDictionary)
                let caStatus = SecItemAdd(caQuery as CFDictionary, nil)

                if caStatus == errSecSuccess || caStatus == errSecDuplicateItem {
                    print("[CSREnroll] Stored CA certificate \(index)")
                } else {
                    print("[CSREnroll] Warning: Failed to store CA cert \(index): \(caStatus)")
                }
            }
        }

        // errSecDuplicateItem above means the CA is already in the keychain
        // under ANOTHER server's label and did not get this one, so the label
        // lookup at connect time would find nothing. Keep the chain by alias
        // as well so this server can always find its own anchors.
        EnrolledCAChain.save(response.trustChain, caName: "\(certificateAlias)-ca")
    }

    /// Clear existing certificates and identities for a given label
    private func clearCertsAndIdentities(label: String) {
        // Delete certificate with this label
        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label
        ]
        SecItemDelete(certQuery as CFDictionary)

        // Delete identity with this label
        let identityQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: label
        ]
        SecItemDelete(identityQuery as CFDictionary)
    }

    /// Validate that certificate and private key can be paired
    private func validateCertificateKeyPairing(certificateAlias: String, privateKeyTag: String) {
        print("[CSREnroll] 🔍 Validating certificate-key pairing...")

        // Check if certificate exists
        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: certificateAlias,
            kSecReturnRef as String: true,
            kSecReturnAttributes as String: true
        ]

        var certItem: CFTypeRef?
        let certStatus = SecItemCopyMatching(certQuery as CFDictionary, &certItem)

        if certStatus == errSecSuccess {
            print("[CSREnroll] ✅ Certificate found with label: \(certificateAlias)")
            if let certDict = certItem as? [String: Any] {
                print("[CSREnroll]    Certificate attributes: \(certDict.keys.joined(separator: ", "))")
            }
        } else {
            print("[CSREnroll] ❌ Certificate NOT found (status: \(certStatus))")
            return
        }

        // Check if private key exists
        let keyQuery: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrApplicationTag as String: privateKeyTag.data(using: .utf8)!,
            kSecReturnRef as String: true,
            kSecReturnAttributes as String: true
        ]

        var keyItem: CFTypeRef?
        let keyStatus = SecItemCopyMatching(keyQuery as CFDictionary, &keyItem)

        if keyStatus == errSecSuccess {
            print("[CSREnroll] ✅ Private key found with tag: \(privateKeyTag)")
            if let keyDict = keyItem as? [String: Any] {
                print("[CSREnroll]    Key attributes: \(keyDict.keys.joined(separator: ", "))")
                if let keyLabel = keyDict[kSecAttrLabel as String] as? String {
                    print("[CSREnroll]    Key label: \(keyLabel)")
                    if keyLabel == certificateAlias {
                        print("[CSREnroll] ✅ Labels match!")
                    } else {
                        print("[CSREnroll] ❌ Label mismatch! Key: '\(keyLabel)' vs Cert: '\(certificateAlias)'")
                    }
                }
            }
        } else {
            print("[CSREnroll] ❌ Private key NOT found (status: \(keyStatus))")
            return
        }

        // Try to find identity by label (alternative method)
        let identityByLabelQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: certificateAlias,
            kSecReturnRef as String: true
        ]

        var identityByLabel: CFTypeRef?
        let identityByLabelStatus = SecItemCopyMatching(identityByLabelQuery as CFDictionary, &identityByLabel)

        if identityByLabelStatus == errSecSuccess {
            print("[CSREnroll] ✅ Identity found by label: \(certificateAlias)")
        } else {
            print("[CSREnroll] ⚠️ Identity NOT found by label (status: \(identityByLabelStatus))")
            print("[CSREnroll]    This means iOS did not auto-create the identity")
        }

        print("[CSREnroll] 🔍 Validation complete")
    }

    // MARK: - Helper Methods

    private func generateAuthHeader(config: CSREnrollmentConfiguration) -> String {
        let credentials = "\(config.username):\(config.password)"
        let credentialsData = credentials.data(using: .utf8)!
        let base64Credentials = credentialsData.base64EncodedString()
        return "Basic \(base64Credentials)"
    }

    private func pemToDER(_ pem: String) throws -> Data {
        // Remove PEM headers/footers and whitespace
        var lines = pem.components(separatedBy: .newlines)
        lines = lines.filter { line in
            !line.contains("-----BEGIN") &&
            !line.contains("-----END") &&
            !line.trimmingCharacters(in: .whitespaces).isEmpty
        }

        let base64String = lines.joined()

        guard let derData = Data(base64Encoded: base64String, options: .ignoreUnknownCharacters) else {
            throw CSREnrollmentError.invalidResponse("Failed to decode PEM certificate")
        }

        return derData
    }
}

// MARK: - Convenience Methods

extension CSREnrollmentService {

    /// Quick enrollment with common defaults
    /// - Parameters:
    ///   - server: Server hostname
    ///   - port: Streaming port (default 8089)
    ///   - enrollmentPort: Enrollment API port (default 8446)
    ///   - username: Username for authentication
    ///   - password: Password for authentication
    ///   - trustSelfSignedCerts: When true (default), accepts self-signed certificates.
    ///                           Set to false for servers with Let's Encrypt or other trusted CA certificates.
    ///   - apiPort: Marti/Mission REST port to save on the server record (#126); nil keeps
    ///              the record's own (unset for a new server).
    func enroll(
        server: String,
        port: Int = 8089,
        enrollmentPort: Int = 8446,
        username: String,
        password: String,
        trustSelfSignedCerts: Bool = true,
        apiPort: UInt16? = nil
    ) async throws -> TAKServer {
        let config = CSREnrollmentConfiguration(
            serverHost: server,
            serverPort: port,
            enrollmentPort: enrollmentPort,
            username: username,
            password: password,
            useSSL: true,
            trustSelfSignedCerts: trustSelfSignedCerts,
            secureAPIPort: apiPort
        )

        return try await enrollWithCSR(config: config)
    }
}
