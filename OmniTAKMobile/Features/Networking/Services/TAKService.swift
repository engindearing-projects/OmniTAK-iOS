import Foundation
import Combine
import CoreLocation
import Network
import Security
import os
#if os(iOS)
import UIKit
#endif

// MARK: - Direct Network Sender (bypasses incomplete Rust FFI)

enum ConnectionProtocol {
    case tcp
    case udp
    case tls
}

/// Shared CSR-enrolled client identity resolver.
///
/// CSR-enrolled (easy-connect) identities live in the keychain under a label
/// equal to the cert's name and are NOT tracked by `CertificateManager`. Both
/// the streaming path (`DirectTCPSender.loadCSREnrolledIdentity`) and the REST
/// mTLS path (`TAKTLSSessionDelegate.resolveClientIdentity`) must resolve
/// them identically, so this is the single source of truth.
///
/// Tries three lookups in order:
///   1. Identity by `kSecAttrLabel` = name (fastest)
///   2. Identity by issuer + serial number from the cert's attributes
///   3. Match by certificate data across all keychain identities (slowest)
///
/// Returns the raw `SecIdentity`. Callers that need a `sec_identity_t` for
/// Network.framework should wrap with `sec_identity_create`.
func resolveCSREnrolledSecIdentity(label name: String) -> SecIdentity? {
    #if DEBUG
    print("🔐 Looking for CSR-enrolled identity with label: \(name)")
    #endif

    // First check if we have a certificate with this label (confirms CSR enrollment was done)
    let certQuery: [String: Any] = [
        kSecClass as String: kSecClassCertificate,
        kSecAttrLabel as String: name,
        kSecReturnRef as String: true,
        kSecReturnAttributes as String: true
    ]

    var certItem: CFTypeRef?
    let certStatus = SecItemCopyMatching(certQuery as CFDictionary, &certItem)

    guard certStatus == errSecSuccess else {
        #if DEBUG
        print("🔍 No CSR-enrolled certificate found for: \(name) (status: \(certStatus))")
        #endif
        Logger.takNetwork.error("CSR identity resolve: no identity for \(name, privacy: .public)")
        return nil
    }

    #if DEBUG
    print("📜 Found certificate with label: \(name)")
    if let certDict = certItem as? [String: Any] {
        print("📜 Certificate attributes: \(certDict.keys.joined(separator: ", "))")
    }
    #endif

    // Method 1: Try to find identity directly by label (fastest)
    let identityByLabelQuery: [String: Any] = [
        kSecClass as String: kSecClassIdentity,
        kSecAttrLabel as String: name,
        kSecReturnRef as String: true
    ]

    var identityRef: CFTypeRef?
    let identityByLabelStatus = SecItemCopyMatching(identityByLabelQuery as CFDictionary, &identityRef)

    if identityByLabelStatus == errSecSuccess, identityRef != nil {
        let identity = identityRef as! SecIdentity
        #if DEBUG
        print("✅ Found SecIdentity by label: \(name)")

        // Validate the identity
        var cert: SecCertificate?
        var key: SecKey?
        if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess &&
           SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess {
            print("✅ Identity validated: both certificate and private key accessible")
        } else {
            print("⚠️ Identity incomplete, but returning identity from label match")
        }
        #endif
        Logger.takNetwork.info("CSR identity resolve: matched via label for \(name, privacy: .public)")
        return identity
    }

    #if DEBUG
    print("⚠️ Identity not found by label (status: \(identityByLabelStatus))")
    #endif

    // Method 2: Query by issuer + serial number (if available in cert attributes)
    if let certDict = certItem as? [String: Any],
       let issuer = certDict[kSecAttrIssuer as String] as? Data,
       let serialNumber = certDict[kSecAttrSerialNumber as String] as? Data {

        #if DEBUG
        print("🔍 Trying identity lookup by issuer + serial...")
        #endif

        let identityByIssuerSerialQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrIssuer as String: issuer,
            kSecAttrSerialNumber as String: serialNumber,
            kSecReturnRef as String: true
        ]

        var identityByIssuerSerial: CFTypeRef?
        let issuerSerialStatus = SecItemCopyMatching(identityByIssuerSerialQuery as CFDictionary, &identityByIssuerSerial)

        if issuerSerialStatus == errSecSuccess, identityByIssuerSerial != nil {
            let identity = identityByIssuerSerial as! SecIdentity
            #if DEBUG
            print("✅ Found SecIdentity by issuer + serial")
            #endif
            Logger.takNetwork.info("CSR identity resolve: matched via issuerSerial for \(name, privacy: .public)")
            return identity
        }

        #if DEBUG
        print("⚠️ Identity not found by issuer + serial (status: \(issuerSerialStatus))")
        #endif
    }

    // Method 3: Fallback - Query all identities and find the one matching our certificate
    #if DEBUG
    print("🔍 Trying certificate data matching (slowest method)...")
    #endif

    let allIdentitiesQuery: [String: Any] = [
        kSecClass as String: kSecClassIdentity,
        kSecReturnRef as String: true,
        kSecMatchLimit as String: kSecMatchLimitAll
    ]

    var identityItems: CFTypeRef?
    let allIdentitiesStatus = SecItemCopyMatching(allIdentitiesQuery as CFDictionary, &identityItems)

    if allIdentitiesStatus == errSecSuccess, let identities = identityItems as? [SecIdentity] {
        // Extract target certificate for comparison
        let targetCert: SecCertificate
        // certItem can be SecCertificate directly or a dictionary with kSecValueRef
        if CFGetTypeID(certItem as CFTypeRef) == SecCertificateGetTypeID() {
            targetCert = certItem as! SecCertificate
        } else if let certDict = certItem as? [String: Any],
                  let certRef = certDict[kSecValueRef as String] {
            targetCert = certRef as! SecCertificate
        } else {
            #if DEBUG
            print("❌ Could not extract certificate for comparison")
            #endif
            Logger.takNetwork.error("CSR identity resolve: no identity for \(name, privacy: .public)")
            return nil
        }

        let targetCertData = SecCertificateCopyData(targetCert)

        for identity in identities {
            var identityCert: SecCertificate?
            if SecIdentityCopyCertificate(identity, &identityCert) == errSecSuccess,
               let cert = identityCert {
                let identityCertData = SecCertificateCopyData(cert)
                if targetCertData == identityCertData {
                    #if DEBUG
                    print("✅ Found matching SecIdentity by certificate data comparison")
                    #endif
                    Logger.takNetwork.info("CSR identity resolve: matched via certData for \(name, privacy: .public)")
                    return identity
                }
            }
        }

        #if DEBUG
        print("⚠️ No matching identity found among \(identities.count) identities")
        #endif
    } else {
        #if DEBUG
        print("⚠️ Failed to query all identities (status: \(allIdentitiesStatus))")
        #endif
    }

    print("❌ Could not find identity for CSR-enrolled certificate: \(name)")
    print("❌ This means the certificate and private key are not properly linked")
    print("❌ Possible causes:")
    print("   1. Private key was not stored with same label as certificate")
    print("   2. Certificate public key doesn't match private key")
    print("   3. iOS keychain did not auto-create the identity")
    Logger.takNetwork.error("CSR identity resolve: no identity for \(name, privacy: .public)")
    return nil
}

/// Direct network sender for CoT messages
/// Supports TCP, UDP, and TLS protocols
///
/// One sender is one dial and at most one connection. TAKService makes a new
/// sender for every dial of a server and never reuses one (the legacy single
/// connection reuses its sender, and a second `connect` ends the first session
/// quietly).
///
/// The session ends once. Whatever ends it (the connection failing, the server
/// closing the stream, a failed send, no answer to a ping, a connect that
/// timed out) goes through `end(reason:)`, which cancels the connection and
/// calls `onConnectionStateChanged(false)` exactly once. `disconnect()` is the
/// operator's own: it cancels quietly and calls nothing. Every callback from
/// the connection first checks that it belongs to the connection this sender
/// still holds and that the session has not ended, so a late callback does
/// nothing.
///
/// Session state lives on `queue`. The few fields that other threads read
/// (`send`, `isConnected`, `endReason`, `serverAnswersPings`) sit behind
/// `stateLock`.
class DirectTCPSender {
    private let queue = DispatchQueue(label: "com.omnitak.network")
    private let queueKey = DispatchSpecificKey<Void>()
    private var currentProtocol: ConnectionProtocol = .tcp

    // Guarded by stateLock. Written on `queue`.
    private let stateLock = NSLock()
    private var connection: NWConnection?
    private var ended = false
    private var storedEndReason: String?
    private var storedServerAnswersPings = false

    // Receive buffer for handling fragmented XML
    private var receiveBuffer: String = ""
    private let bufferLock = NSLock()

    // Callbacks
    var onMessageReceived: ((String) -> Void)?
    var onConnectionStateChanged: ((Bool) -> Void)?

    // Statistics
    private(set) var bytesReceived: Int = 0
    private(set) var messagesReceived: Int = 0

    init() {
        queue.setSpecific(key: queueKey, value: ())
    }

    /// True while the session is up. False from the moment it ended.
    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !ended, let connection = connection else { return false }
        return connection.state == .ready
    }

    /// Why the session ended on its own, for example "Closed by server" or
    /// "No response from server". Nil while it is up, and after `disconnect()`.
    var endReason: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedEndReason
    }

    /// True once this server has answered a ping. A fact about the server, not
    /// about one connection: set it before `connect` to carry it over from the
    /// previous sender for the same server, read it after the session ended.
    var serverAnswersPings: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return storedServerAnswersPings
        }
        set {
            stateLock.lock()
            storedServerAnswersPings = newValue
            stateLock.unlock()
        }
    }

    /// The uid of the ping this sender sends. TAKService sets it to the device
    /// uid plus "-ping", read on the main thread when it makes the sender.
    var pingUID: () -> String = { "OmniTAK-ping" }

    /// Liveness timings (TCP and TLS). Set before `connect`; tests shorten them.
    var livenessTiming = TAKLinkLiveness.Timing()

    /// The switch in Network Preferences. Read on every tick, so flipping it
    /// takes effect without reconnecting.
    static let monitorServerConnectionsKey = "monitorServerConnections"

    // Connection-establishment timeout. NWConnection's `.waiting` state can
    // persist indefinitely (unreachable host, stalled TLS handshake), which
    // left the UI stuck on "Connecting..." until the app was restarted (#40).
    // If no `.ready` or `.failed` arrives in this window, we fail the attempt
    // and tear down the connection so the user can retry. Set before `connect`.
    var connectTimeoutSeconds: TimeInterval = 15
    private var connectTimeoutTask: DispatchWorkItem?
    private var dialCompletion: ((Bool) -> Void)?

    // Liveness state, on `queue` only.
    private var liveness: TAKLinkLiveness?
    private var livenessTimer: DispatchSourceTimer?
    private var lastPingUID: String?
    /// The host and port of the last dial, on `queue`. A reused sender (the older
    /// single connection) that is pointed at another server forgets that the
    /// last one answered pings.
    private var lastDial: (host: String, port: UInt16)?

    /// TCP keepalive for TCP and TLS: the first probe after 30 s idle, then
    /// every 10 s, and the connection is dropped after 3 unanswered probes.
    /// Not applicable to UDP.
    static func makeTCPOptions() -> NWProtocolTCP.Options {
        let options = NWProtocolTCP.Options()
        options.enableKeepalive = true
        options.keepaliveIdle = 30
        options.keepaliveInterval = 10
        options.keepaliveCount = 3
        return options
    }

    /// The live connection, or nil. For tests.
    var activeConnection: NWConnection? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connection
    }

    /// The parameters of the live connection, for tests.
    var connectionParameters: NWParameters? { activeConnection?.parameters }

    func connect(host: String, port: UInt16, protocolType: String = "tcp", useTLS: Bool = false, certificateName: String? = nil, certificatePassword: String? = nil, caCertificateName: String? = nil, caCertificatePassword: String? = nil, allowLegacyTLS: Bool = false, allowUntrustedTLS: Bool = false, completion: @escaping (Bool) -> Void) {
        // Create endpoint with explicit IPv4 if possible
        let nwHost: NWEndpoint.Host
        if let ipv4 = IPv4Address(host) {
            nwHost = NWEndpoint.Host.ipv4(ipv4)
            #if DEBUG
            print("🌐 Using explicit IPv4: \(host)")
            #endif
        } else {
            nwHost = NWEndpoint.Host(host)
            #if DEBUG
            print("🌐 Using hostname: \(host)")
            #endif
        }

        let endpoint = NWEndpoint.hostPort(
            host: nwHost,
            port: NWEndpoint.Port(rawValue: port)!
        )

        // Determine protocol and parameters
        let parameters: NWParameters

        if useTLS || protocolType.lowercased() == "tls" {
            // TLS over TCP
            currentProtocol = .tls
            let tlsOptions = NWProtocolTLS.Options()

            // Configure TLS settings for TAK Server compatibility
            let secOptions = tlsOptions.securityProtocolOptions

            // Support TLS 1.2 and 1.3 (TAK servers may use either)
            // For extremely old servers, allow TLS 1.0/1.1 (security risk - opt-in only)
            if allowLegacyTLS {
                #if DEBUG
                print("⚠️  WARNING: Allowing legacy TLS 1.0+ (security risk)")
                #endif
                sec_protocol_options_set_min_tls_protocol_version(secOptions, tls_protocol_version_t(rawValue: 769)!) // TLS 1.0
            } else {
                // TLS 1.2 is minimum for secure legacy TAK server compatibility
                sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
            }

            // Set max to TLS 1.3 for modern servers
            sec_protocol_options_set_max_tls_protocol_version(secOptions, .TLSv13)

            // Add legacy cipher suites for older TAK servers
            // These are commonly needed for TAK servers running older OpenSSL versions
            sec_protocol_options_append_tls_ciphersuite(secOptions, tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384))!)
            sec_protocol_options_append_tls_ciphersuite(secOptions, tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256))!)
            sec_protocol_options_append_tls_ciphersuite(secOptions, tls_ciphersuite_t(rawValue: UInt16(TLS_RSA_WITH_AES_256_GCM_SHA384))!)
            sec_protocol_options_append_tls_ciphersuite(secOptions, tls_ciphersuite_t(rawValue: UInt16(TLS_RSA_WITH_AES_128_GCM_SHA256))!)

            // For very old TAK servers (use with caution)
            sec_protocol_options_append_tls_ciphersuite(secOptions, tls_ciphersuite_t(rawValue: UInt16(TLS_RSA_WITH_AES_256_CBC_SHA))!)
            sec_protocol_options_append_tls_ciphersuite(secOptions, tls_ciphersuite_t(rawValue: UInt16(TLS_RSA_WITH_AES_128_CBC_SHA))!)

            // Configure server certificate verification for self-signed/custom CA certs
            // TAK servers typically use self-signed certificates or custom CA

            // Load CA certificate if provided for proper server verification
            var caCertificates: [SecCertificate] = []
            if let caName = caCertificateName, !caName.isEmpty {
                #if DEBUG
                print("🔐 Loading CA certificate: \(caName)")
                #endif
                if let caCerts = DirectTCPSender.loadCACertificates(name: caName) {
                    caCertificates = caCerts
                    #if DEBUG
                    print("✅ Loaded \(caCerts.count) CA certificate(s)")
                    #endif
                }
            }

            // #127: the explicit "Trust untrusted certificates" opt-in wins even
            // when a truststore is stored (every app-enrolled server has one),
            // the same precedence TAKTLSTrustMode.resolve applies to the REST
            // session. Before this the toggle was unreachable for those servers.
            #if DEBUG
            print("🔐 Stream trust mode: \(TAKTLSTrustMode.resolve(allowUntrustedTLS: allowUntrustedTLS, anchors: caCertificates).label)")
            #endif
            if !allowUntrustedTLS && !caCertificates.isEmpty {
                // Pin the server to the provided/enrolled CA. The server's
                // certificate must chain to one of our CA anchors OR a system
                // root (so publicly-trusted / Let's Encrypt servers validate
                // too — one easy-connect QR works for both). We use a Basic
                // X.509 policy instead of the default SSL policy so TAK servers
                // whose cert CN/SAN doesn't match the public hostname still
                // connect (hostname mismatch is common on TAK server certs),
                // while a forged certificate that does NOT chain to a trusted
                // CA is rejected — no more blanket accept-all.
                #if DEBUG
                print("🔒 Pinning server certificate to CA (chain-validated, hostname-lenient)")
                #endif

                sec_protocol_options_set_verify_block(secOptions, { (metadata, trust, complete) in
                    let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()

                    // Validate the chain + validity period, not the hostname.
                    SecTrustSetPolicies(secTrust, SecPolicyCreateBasicX509())

                    // Our CA anchors in ADDITION to the system roots
                    // (Only=false keeps Let's Encrypt / publicly-trusted certs working).
                    SecTrustSetAnchorCertificates(secTrust, caCertificates as CFArray)
                    SecTrustSetAnchorCertificatesOnly(secTrust, false)

                    var error: CFError?
                    let trusted = SecTrustEvaluateWithError(secTrust, &error)

                    #if DEBUG
                    if trusted {
                        print("✅ Server certificate chain verified against trusted CA")
                    } else {
                        print("❌ Server certificate REJECTED — does not chain to a trusted CA: \(error?.localizedDescription ?? "unknown")")
                    }
                    #endif

                    // Enforce the result. A server that can't prove it chains to
                    // a CA we trust is rejected (prevents MITM on the stream).
                    complete(trusted)
                }, .global())
            } else if allowUntrustedTLS {
                // The user explicitly enabled "Trust untrusted certificates"
                // for this server — accept any server certificate, even when
                // a truststore is stored (#127).
                // MITM risk; surfaced with a warning in the server form UI.
                sec_protocol_options_set_peer_authentication_required(secOptions, false)

                #if DEBUG
                print("🔓 allowUntrustedTLS enabled for this server - accepting ANY server certificate (MITM risk)")
                #endif

                sec_protocol_options_set_verify_block(secOptions, { (metadata, trust, complete) in
                    #if DEBUG
                    print("🔓 TLS verify block called - accepting server certificate (explicit user opt-in)")
                    #endif
                    complete(true)
                }, .global())
            } else {
                // No CA certificate and no explicit opt-in: DEFAULT is proper
                // system trust evaluation against the device's root store.
                // Self-signed TAK servers must either provide a truststore
                // (data package / enrollment) or the user must explicitly
                // enable "Trust untrusted certificates" in the server form.
                #if DEBUG
                print("🔒 No CA certificate - using system trust evaluation (default)")
                #endif

                sec_protocol_options_set_verify_block(secOptions, { (metadata, trust, complete) in
                    let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()

                    var error: CFError?
                    let trusted = SecTrustEvaluateWithError(secTrust, &error)

                    #if DEBUG
                    if trusted {
                        print("✅ Server certificate verified against system roots")
                    } else {
                        print("❌ Server certificate REJECTED by system trust: \(error?.localizedDescription ?? "unknown") — enable 'Trust untrusted certificates' for this server if it uses a self-signed cert without a truststore")
                    }
                    #endif

                    complete(trusted)
                }, .global())
            }

            // Note: TLS negotiation monitoring is macOS-only
            // On iOS, check connection logs for TLS details

            // Configure client certificate if provided
            var clientIdentity: sec_identity_t? = nil

            if let certName = certificateName, !certName.isEmpty {
                #if DEBUG
                print("🔐 Configuring client certificate: \(certName)")
                #endif
                clientIdentity = loadClientCertificate(name: certName, password: certificatePassword ?? "")
            }

            if let identity = clientIdentity {
                // Set the local identity for the TLS connection
                sec_protocol_options_set_local_identity(secOptions, identity)

                // CRITICAL: Set challenge block to respond when server requests client certificate
                // This is required for mTLS - the server asks for our certificate during handshake
                sec_protocol_options_set_challenge_block(secOptions, { (metadata, completionHandler) in
                    #if DEBUG
                    print("🔐 TLS challenge received - providing client certificate")
                    #endif
                    completionHandler(identity)
                }, .main)

                #if DEBUG
                print("✅ Client certificate configured with challenge block")
                #endif
            } else {
                #if DEBUG
                print("⚠️ No client certificate available - mTLS will fail")
                #endif
            }

            parameters = NWParameters(tls: tlsOptions, tcp: Self.makeTCPOptions())

            // Force IPv4 for localhost/127.0.0.1 connections
            if host.contains("127.0.0.1") || host.contains("localhost") {
                parameters.requiredInterfaceType = .loopback
                parameters.preferNoProxies = true
            }

            #if DEBUG
            if allowLegacyTLS {
                print("🔒 Using TLS/SSL (TLS 1.0-1.3, legacy mode, legacy cipher suites, accepting self-signed certs)")
            } else {
                print("🔒 Using TLS/SSL (TLS 1.2-1.3, legacy cipher suites enabled, accepting self-signed certs)")
            }
            #endif
        } else if protocolType.lowercased() == "udp" {
            // UDP
            currentProtocol = .udp
            parameters = NWParameters.udp
            #if DEBUG
            print("📡 Using UDP")
            #endif
        } else {
            // TCP (default)
            currentProtocol = .tcp
            parameters = NWParameters(tls: nil, tcp: Self.makeTCPOptions())

            // Force IPv4 for localhost/127.0.0.1 connections
            if host.contains("127.0.0.1") || host.contains("localhost") {
                parameters.requiredInterfaceType = .loopback
                parameters.preferNoProxies = true
            }

            #if DEBUG
            print("🔌 Using TCP")
            #endif
        }

        startSession(host: host, port: port, endpoint: endpoint, parameters: parameters, completion: completion)
    }

    // MARK: - Session

    /// Run `body` on `queue`, or straight away when already there.
    private func onQueue<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }

    private func startSession(host: String, port: UInt16, endpoint: NWEndpoint, parameters: NWParameters, completion: @escaping (Bool) -> Void) {
        onQueue {
            // A second connect on the same sender (the legacy single connection
            // is reused) ends the first session quietly.
            releaseSession()

            // Another server than the last dial's: what was learned about that one
            // does not carry over. A new sender that was given the fact before its
            // first dial (TAKService does this for the same server) keeps it.
            if let last = lastDial, last.host != host || last.port != port {
                serverAnswersPings = false
            }
            lastDial = (host, port)

            let conn = NWConnection(to: endpoint, using: parameters)
            stateLock.lock()
            connection = conn
            ended = false
            storedEndReason = nil
            stateLock.unlock()
            dialCompletion = completion
            lastPingUID = nil

            conn.stateUpdateHandler = { [weak self, weak conn] state in
                guard let self = self, let conn = conn else { return }
                self.handleState(state, of: conn)
            }

            let timeout = DispatchWorkItem { [weak self, weak conn] in
                guard let self = self, let conn = conn, self.owns(conn) else { return }
                let seconds = self.connectTimeoutSeconds.rounded() == self.connectTimeoutSeconds
                    ? "\(Int(self.connectTimeoutSeconds))" : "\(self.connectTimeoutSeconds)"
                Logger.takNetwork.error("Connect timed out after \(seconds, privacy: .public)s")
                self.end(reason: "Connect timed out after \(seconds)s")
            }
            connectTimeoutTask = timeout
            queue.asyncAfter(deadline: .now() + connectTimeoutSeconds, execute: timeout)

            conn.start(queue: queue)
        }
    }

    /// True while `conn` is the connection this sender holds and the session
    /// has not ended. Every callback from a connection starts with this.
    private func owns(_ conn: NWConnection) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !ended && connection === conn
    }

    private func handleState(_ state: NWConnection.State, of conn: NWConnection) {
        guard owns(conn) else { return }
        switch state {
        case .ready:
            connectTimeoutTask?.cancel()
            connectTimeoutTask = nil
            let proto = "\(currentProtocol)"
            Logger.takNetwork.info("Connected via \(proto, privacy: .public)")
            startLiveness(for: conn)
            onConnectionStateChanged?(true)
            // Start the receive loop
            startReceiveLoop(on: conn)
            completeDial(success: true)
        case .failed(let error):
            let errStr = "\(error)"
            Logger.takNetwork.error("Connection failed: \(errStr, privacy: .public)")
            end(reason: "Connection failed: \(errStr)")
        case .waiting(let error):
            let errStr = "\(error)"
            Logger.takNetwork.debug("Waiting to connect: \(errStr, privacy: .public)")
            // A refusal says nobody is listening on that port. NWConnection would
            // keep the dial in .waiting until the connect timeout, which makes
            // every attempt on the backoff 15 s longer than its delay and picks a
            // server that comes back mid-attempt up late. End the dial now.
            // UDP has no connect to refuse: only .failed and .cancelled end it.
            if currentProtocol != .udp, case .posix(let code) = error, code == .ECONNREFUSED {
                end(reason: "Connection refused")
                return
            }
            // Any other .waiting error: don't end here. NWConnection can sit in
            // .waiting forever (unreachable host, stalled handshake). The connect
            // timeout ends the session if we never reach .ready.
        case .cancelled:
            // A cancel this sender asked for is ignored by owns(): end() and
            // disconnect() drop the connection first. This one came from outside.
            Logger.takNetwork.info("Connection cancelled")
            end(reason: "Connection cancelled")
        default:
            break
        }
    }

    private func completeDial(success: Bool) {
        guard let completion = dialCompletion else { return }
        dialCompletion = nil
        completion(success)
    }

    /// Stop the timers, drop the liveness state and cancel the connection.
    /// Quiet: no callback. On `queue`.
    private func releaseSession() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        livenessTimer?.cancel()
        livenessTimer = nil
        liveness = nil
        stateLock.lock()
        let old = connection
        connection = nil
        stateLock.unlock()
        old?.cancel()
        clearReceiveBuffer()
    }

    /// The session is over. Happens once: the first reason wins, later calls do
    /// nothing. Cancels the connection, then reports it down to the owner.
    /// On `queue`.
    private func end(reason: String) {
        stateLock.lock()
        if ended {
            stateLock.unlock()
            return
        }
        ended = true
        storedEndReason = reason
        stateLock.unlock()

        Logger.takNetwork.info("Connection ended: \(reason, privacy: .public)")
        let completion = dialCompletion
        dialCompletion = nil
        releaseSession()
        completion?(false)
        onConnectionStateChanged?(false)
    }

    // MARK: - Liveness (TCP and TLS)

    private func startLiveness(for conn: NWConnection) {
        // A UDP "connection" has nothing to ping.
        guard currentProtocol != .udp else { return }
        liveness = TAKLinkLiveness(
            now: DispatchTime.now().uptimeNanoseconds,
            serverAnswersPings: serverAnswersPings,
            timing: livenessTiming
        )
        let interval = max(livenessTiming.tick, 0.01)
        let nanos = Int(interval * 1_000_000_000)
        // Each look is scheduled after the previous one, so the leeway adds up: at
        // 10% of a 5 s tick the looks were 5.4 s apart and the first ping came after
        // 16 s, not 15. 100 ms at most keeps three ticks close to the rules' 15 s.
        let leeway = DispatchTimeInterval.nanoseconds(min(nanos / 10, 100_000_000))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, leeway: leeway)
        timer.setEventHandler { [weak self, weak conn] in
            guard let self = self, let conn = conn else { return }
            self.livenessTick(for: conn)
            // The next look is a full tick after this one. A repeating timer
            // would fire two looks close together when it catches up after the
            // process was stalled, and the rules want a second look to be a
            // real second chance for the answer to be read.
            guard self.owns(conn), let timer = self.livenessTimer else { return }
            timer.schedule(deadline: .now() + interval, leeway: leeway)
        }
        livenessTimer = timer
        timer.resume()
    }

    private func livenessTick(for conn: NWConnection) {
        guard owns(conn), liveness != nil else { return }
        // The switch in Network Preferences, read every tick so it works without
        // reconnecting. Off: no ping and no give-up.
        let monitored = UserDefaults.standard.object(forKey: Self.monitorServerConnectionsKey) as? Bool ?? true
        guard monitored else { return }

        switch liveness?.tick(now: DispatchTime.now().uptimeNanoseconds) {
        case .sendPing:
            sendPing(on: conn)
        case .giveUp:
            end(reason: "No response from server")
        case .nothing, .none:
            break
        }
    }

    /// Send the ping. Never waits for it: a write that blocks on a dead path
    /// must not stop the check that would catch it.
    private func sendPing(on conn: NWConnection) {
        let uid = pingUID()
        lastPingUID = uid
        guard let data = (TAKPing.xml(uid: uid, now: Date()) + "\n").data(using: .utf8) else { return }
        conn.send(content: data, completion: .contentProcessed { [weak self, weak conn] error in
            guard let error = error else { return }
            self?.queue.async {
                guard let self = self, let conn = conn, self.owns(conn) else { return }
                Logger.takNetwork.error("Ping send failed: \(String(describing: error), privacy: .public)")
                self.end(reason: "Send failed: \(error)")
            }
        })
    }

    // MARK: - Continuous Receive Loop

    private func startReceiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak conn] data, _, isComplete, error in
            guard let self = self, let conn = conn, self.owns(conn) else { return }

            if let error = error {
                Logger.takNetwork.error("Receive error: \(String(describing: error), privacy: .public)")
                if self.currentProtocol == .udp {
                    // As on main: a UDP error is logged and does not end the
                    // connection (a closed port answers with an ICMP error, an
                    // oversized datagram fails to send). Only .failed and
                    // .cancelled end a UDP session. Keep receiving while it is up.
                    if conn.state == .ready { self.startReceiveLoop(on: conn) }
                    return
                }
                self.end(reason: "Receive error: \(error)")
                return
            }

            if let data = data, !data.isEmpty {
                self.bytesReceived += data.count
                self.liveness?.received(now: DispatchTime.now().uptimeNanoseconds)
                self.processReceivedData(data)
            }

            // On a stream the end of the data is the server closing it. On UDP
            // every datagram is a complete message, so it says nothing about
            // the connection.
            if isComplete && self.currentProtocol != .udp {
                #if DEBUG
                print("🔌 DirectNetwork: Connection closed by server")
                #endif
                self.end(reason: "Closed by server")
                return
            }

            // Continue receiving
            self.startReceiveLoop(on: conn)
        }
    }

    private func processReceivedData(_ data: Data) {
        guard let receivedString = String(data: data, encoding: .utf8) else {
            #if DEBUG
            print("⚠️ DirectNetwork: Failed to decode received data as UTF-8")
            #endif
            return
        }

        #if DEBUG
        print("📥 DirectNetwork: Received \(data.count) bytes")
        #endif

        bufferLock.lock()
        receiveBuffer += receivedString
        bufferLock.unlock()

        // Extract complete XML messages from buffer
        extractAndProcessMessages()
    }

    private func extractAndProcessMessages() {
        bufferLock.lock()
        defer { bufferLock.unlock() }

        // Use CoTMessageParser to extract complete messages
        let (messages, remaining) = CoTMessageParser.extractCompleteMessages(from: receiveBuffer)

        #if DEBUG
        if !messages.isEmpty {
            print("📨 DirectNetwork: Extracted \(messages.count) complete message(s) from buffer")
        }
        #endif

        // Update buffer with remaining incomplete data
        receiveBuffer = remaining

        // Process each complete message
        for message in messages {
            // The ping exchange is not CoT data: look at it before the validity
            // check, which only accepts double-quoted attributes (a TAK Server
            // writes its pong with single quotes). A pong, or our own ping sent
            // back, shows the server answers pings. Another client's ping,
            // relayed by a server that answers none, proves nothing. All of it
            // is consumed: not counted, not passed on. Runs on `queue`, like
            // the rest of the liveness state.
            let frame = TAKPing.classify(message, lastPingUID: lastPingUID)
            if frame.isPingTraffic {
                if frame.answersOurPing {
                    liveness?.answered()
                    serverAnswersPings = true
                }
                continue
            }

            if CoTMessageParser.isValidCoTMessage(message) {
                messagesReceived += 1
                #if DEBUG
                print("📨 DirectNetwork: Complete message #\(messagesReceived) extracted (\(message.count) chars)")
                // Show message preview to help debug
                let preview = message.prefix(200)
                print("   📄 Preview: \(preview)...")
                #endif

                // Call the message handler
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else {
                        #if DEBUG
                        print("❌ DirectNetwork: self is nil, cannot call onMessageReceived!")
                        #endif
                        return
                    }
                    if self.onMessageReceived == nil {
                        #if DEBUG
                        print("❌ DirectNetwork: onMessageReceived callback is nil! Messages won't be processed!")
                        #endif
                    } else {
                        #if DEBUG
                        print("✅ DirectNetwork: Calling onMessageReceived callback")
                        #endif
                        self.onMessageReceived?(message)
                    }
                }
            } else {
                #if DEBUG
                print("⚠️ DirectNetwork: Invalid CoT message discarded")
                print("   📄 Invalid message preview: \(message.prefix(200))...")
                #endif
            }
        }

        // Warn if buffer is getting too large (potential memory leak)
        if receiveBuffer.count > 100000 {
            #if DEBUG
            print("⚠️ DirectNetwork: Buffer size warning: \(receiveBuffer.count) chars")
            #endif
            // Clear buffer if it's absurdly large (malformed data protection)
            if receiveBuffer.count > 1000000 {
                print("❌ DirectNetwork: Buffer overflow protection - clearing buffer")
                receiveBuffer = ""
            }
        }
    }

    func clearReceiveBuffer() {
        bufferLock.lock()
        receiveBuffer = ""
        bufferLock.unlock()
    }

    func getReceiveBufferSize() -> Int {
        bufferLock.lock()
        let size = receiveBuffer.count
        bufferLock.unlock()
        return size
    }

    /// May be called from any thread. False when there is no live session.
    func send(xml: String) -> Bool {
        stateLock.lock()
        let live = !ended
        let held = connection
        stateLock.unlock()

        // Enhanced diagnostic logging for connection state issues
        guard live, let connection = held else {
            print("❌ DirectNetwork: Connection is nil")
            return false
        }

        guard connection.state == .ready else {
            print("❌ DirectNetwork: Connection not ready - state: \(connection.state)")
            // Log what state the connection is actually in
            switch connection.state {
            case .setup:
                print("  → Connection is in setup state")
            case .waiting(let error):
                print("  → Connection is waiting: \(error)")
            case .preparing:
                print("  → Connection is preparing")
            case .ready:
                print("  → Connection is ready (should not see this)")
            case .failed(let error):
                print("  → Connection failed: \(error)")
            case .cancelled:
                print("  → Connection was cancelled")
            @unknown default:
                print("  → Unknown connection state")
            }
            return false
        }

        // TAK servers expect messages terminated with newline
        let message = xml + "\n"

        guard let data = message.data(using: .utf8) else {
            print("❌ DirectNetwork: Failed to encode XML")
            return false
        }

        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            if let error = error {
                print("❌ DirectNetwork: Send failed: \(error)")
                // A failed write ends a TCP or TLS session instead of leaving it
                // "connected". On UDP an error is only logged, as on main.
                self?.queue.async {
                    guard let self = self, let conn = connection, self.owns(conn) else { return }
                    guard self.currentProtocol != .udp else { return }
                    self.end(reason: "Send failed: \(error)")
                }
            } else {
                #if DEBUG
                print("📤 DirectNetwork: Sent \(data.count) bytes")
                #endif
            }
        })

        return true
    }

    /// The operator's own disconnect. Cancels the connection and calls nothing:
    /// not the state callback, not the completion of a dial still in flight.
    func disconnect() {
        onQueue {
            stateLock.lock()
            ended = true
            stateLock.unlock()
            dialCompletion = nil
            releaseSession()
        }
        #if DEBUG
        print("🔌 DirectNetwork: Disconnected")
        #endif
    }

    func resetStatistics() {
        bytesReceived = 0
        messagesReceived = 0
    }

    private func loadClientCertificate(name: String, password: String) -> sec_identity_t? {
        // Try loading from CertificateManager first (Keychain storage)
        if let cert = CertificateManager.shared.certificates.first(where: { $0.name == name }) {
            #if DEBUG
            print("🔐 Loading certificate from CertificateManager: \(name)")
            #endif

            do {
                let identity = try CertificateManager.shared.getIdentity(for: cert.id)
                return sec_identity_create(identity)
            } catch {
                print("⚠️ Failed to load from CertificateManager: \(error.localizedDescription)")
                // Fall through to try other sources
            }
        }

        // Try loading CSR-enrolled certificate (stored by CSREnrollmentService)
        if let identity = loadCSREnrolledIdentity(name: name) {
            #if DEBUG
            print("🔐 Loaded CSR-enrolled certificate: \(name)")
            #endif
            return identity
        }

        // A copy an earlier build left in Documents. Nothing writes one any more, and
        // CertificateStorageMigration removes them once the keychain copy can be read with the
        // phone locked. Until that has finished, this copy is what a locked re-dial uses.
        // After it has, a file in that folder is never read: Documents can be written to from
        // the Files app, and a certificate must not come from there.
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let certificatesPath = CertificateStorageMigration.certificatesFolder(in: documentsPath)
        let docCertPath = certificatesPath.appendingPathComponent("\(name).p12")

        if !CertificateStorageMigration.hasFinished(), FileManager.default.fileExists(atPath: docCertPath.path) {
            #if DEBUG
            print("📂 Found certificate in Documents: \(docCertPath.path)")
            #endif

            if let identity = loadP12Identity(from: docCertPath, password: password) {
                return identity
            }
        }

        // Fallback: Look for .p12 file in app bundle
        guard let certPath = Bundle.main.path(forResource: name, ofType: "p12") else {
            print("❌ Certificate file not found: \(name).p12")
            print("   Searched in: CertificateManager, CSR-enrolled, Documents/Certificates, and app bundle")
            return nil
        }

        #if DEBUG
        print("📂 Found certificate in app bundle: \(certPath)")
        #endif

        let bundleCertURL = URL(fileURLWithPath: certPath)
        return loadP12Identity(from: bundleCertURL, password: password)
    }

    /// Load identity from CSR-enrolled certificate (TAKaware approach - query by label)
    private func loadCSREnrolledIdentity(name: String) -> sec_identity_t? {
        guard let id = resolveCSREnrolledSecIdentity(label: name) else { return nil }
        return sec_identity_create(id)
    }

    private func loadP12Identity(from url: URL, password: String) -> sec_identity_t? {
        // Load certificate data
        guard let certData = try? Data(contentsOf: url) else {
            print("❌ Failed to read certificate data from: \(url.path)")
            return nil
        }

        // Single SecPKCS12Import owner: CertificateImportPipeline
        guard let identity = CertificateImportPipeline.parseIdentity(certData, password: password) else {
            print("❌ No identity found in certificate (or wrong password)")
            return nil
        }

        // Convert SecIdentity to sec_identity_t
        return sec_identity_create(identity)
    }

    /// Load CA certificates from keychain by label.
    /// Static + internal (not private): TAKAPIConfiguration derives the
    /// REST session's CA-anchored trust mode from the same truststore.
    static func loadCACertificates(name: String) -> [SecCertificate]? {
        guard var certificates = storedCACertificates(name: name) else { return nil }
        // The label finds a truststore's first certificate only. The rest are
        // in the chain recorded for it.
        let known = Set(certificates.map { SecCertificateCopyData($0) as Data })
        certificates += (EnrolledCAChain.load(caName: name) ?? []).filter {
            !known.contains(SecCertificateCopyData($0) as Data)
        }
        return certificates
    }

    private static func storedCACertificates(name: String) -> [SecCertificate]? {
        #if DEBUG
        print("🔐 Looking for CA certificate with label: \(name)")
        #endif

        // Query for certificates with this label
        let query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: name,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecSuccess, let resultRef = result {
            // Check if result is an array of certificates
            if CFGetTypeID(resultRef) == CFArrayGetTypeID() {
                if let certificates = resultRef as? [SecCertificate] {
                    #if DEBUG
                    print("✅ Found \(certificates.count) CA certificate(s) with label: \(name)")
                    #endif
                    return certificates
                }
            }
            // Check if result is a single certificate
            else if CFGetTypeID(resultRef) == SecCertificateGetTypeID() {
                let certificate = resultRef as! SecCertificate
                #if DEBUG
                print("✅ Found 1 CA certificate with label: \(name)")
                #endif
                return [certificate]
            }
        }

        // Try without the exact label match (maybe stored with suffix)
        let prefixQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecReturnRef as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]

        var allCerts: CFTypeRef?
        let allStatus = SecItemCopyMatching(prefixQuery as CFDictionary, &allCerts)

        if allStatus == errSecSuccess, let certDicts = allCerts as? [[String: Any]] {
            var matchingCerts: [SecCertificate] = []
            for certDict in certDicts {
                if let label = certDict[kSecAttrLabel as String] as? String,
                   label.hasPrefix(name),
                   let certRef = certDict[kSecValueRef as String] {
                    // Verify it's actually a SecCertificate
                    if CFGetTypeID(certRef as CFTypeRef) == SecCertificateGetTypeID() {
                        let cert = certRef as! SecCertificate
                        matchingCerts.append(cert)
                        #if DEBUG
                        print("✅ Found CA certificate with prefix label: \(label)")
                        #endif
                    }
                }
            }
            if !matchingCerts.isEmpty {
                return matchingCerts
            }
        }

        // Nothing under this label: the CA may be in the keychain under
        // another server's label (see EnrolledCAChain). Use the chain the
        // enrollment recorded for this server.
        if let enrolled = EnrolledCAChain.load(caName: name) {
            #if DEBUG
            print("✅ Using \(enrolled.count) enrolled CA certificate(s) recorded for: \(name)")
            #endif
            return enrolled
        }

        #if DEBUG
        print("⚠️ No CA certificate found with label: \(name) (status: \(status))")
        #endif

        return nil
    }
}

// MARK: - Connection State Snapshot

struct ReconnectionState {
    var isReconnecting: Bool = false
    var attemptNumber: Int = 0
    var maxAttempts: Int = 5
}

struct ConnectionStateSnapshot {
    var isConnected: Bool
    var status: String
    var reconnectionState: ReconnectionState
    var serverName: String?
    var protocolType: String?
    var lastConnectedTime: Date?

    static var disconnected: ConnectionStateSnapshot {
        ConnectionStateSnapshot(
            isConnected: false,
            status: "Disconnected",
            reconnectionState: ReconnectionState(),
            serverName: nil,
            protocolType: nil,
            lastConnectedTime: nil
        )
    }

    static func connected(serverName: String, protocolType: String) -> ConnectionStateSnapshot {
        ConnectionStateSnapshot(
            isConnected: true,
            status: "Connected",
            reconnectionState: ReconnectionState(),
            serverName: serverName,
            protocolType: protocolType,
            lastConnectedTime: Date()
        )
    }

    static func connecting(serverName: String) -> ConnectionStateSnapshot {
        ConnectionStateSnapshot(
            isConnected: false,
            status: "Connecting...",
            reconnectionState: ReconnectionState(),
            serverName: serverName,
            protocolType: nil,
            lastConnectedTime: nil
        )
    }

    static func reconnecting(attempt: Int, maxAttempts: Int) -> ConnectionStateSnapshot {
        ConnectionStateSnapshot(
            isConnected: false,
            status: "Reconnecting...",
            reconnectionState: ReconnectionState(isReconnecting: true, attemptNumber: attempt, maxAttempts: maxAttempts),
            serverName: nil,
            protocolType: nil,
            lastConnectedTime: nil
        )
    }
}

// MARK: - CoT Event Models

// CoT Event Model
struct CoTEvent {
    let uid: String
    let type: String
    let time: Date
    let point: CoTPoint
    let detail: CoTDetail
    /// #178 — wall-clock time this event was last received/ingested (NOT the CoT
    /// `time` attribute — that's the producer's clock and can lag the link).
    /// Stamped by CoTEventHandler at ingest. Nil means "never ingested through the
    /// handler" (e.g. a freshly-built local event before ingest). Defaulted so
    /// every existing CoTEvent(...) call site keeps compiling.
    var receivedAt: Date? = nil
    /// #180 — which transport carried this event (TAK server vs mesh vs local),
    /// tagged at the ingest point. Nil when unknown. Display/debug only — never
    /// rides the wire.
    var source: CoTSource? = nil
    /// #137: the CoT `how` attribute of the <event> tag: how the position was
    /// obtained. `m-...` (e.g. `m-g`, machine GPS) is a device reporting where it
    /// is; `h-...` (e.g. `h-e`, `h-g-i-g-o`) is a person placing something. Nil
    /// when the event did not come from CoT XML that carried one. The contact max
    /// age only governs `m-` reports (ContactMaxAge.appliesTo).
    var how: String? = nil
}

struct CoTPoint {
    let lat: Double
    let lon: Double
    let hae: Double
    let ce: Double
    let le: Double
}

struct CoTDetail {
    let callsign: String
    let team: String?
    /// Role string from the CoT `<__group role="...">` attribute (e.g. "Team Lead", "TeamMember").
    /// Nil when absent (encoder will fall back to the TeamMember default).
    let teamRole: String?
    // Enhanced fields
    let speed: Double?
    let course: Double?
    let remarks: String?
    let battery: Int?
    let device: String?
    let platform: String?
    /// Issue #75 — `usericon iconsetpath` from the CoT `<usericon>` element
    /// (e.g. `COT_MAPPING_SPOTMAP/red`), used to resolve the TAK icon.
    var iconsetPath: String? = nil
    /// Issue #75 — signed ARGB color from the CoT `<color>` element.
    var argbColor: Int? = nil
}

// MARK: - Server Connection State

/// One server the operator has switched on, and where its link stands. TAKService
/// keeps one per server in `serverConnections`; its presence means the operator
/// wants the server connected, so a dropped or failed link is dialed again until
/// the entry is removed. The rules below are plain state changes with no sockets
/// and no timers, so they can be tested without the TAKService singleton. The
/// caller holds `connectionsLock` and does the dialing and the scheduling.
struct ServerConnectionState {
    enum Phase: Equatable {
        /// A dial is in flight.
        case dialing
        /// Up since this uptime (DispatchTime.now().uptimeNanoseconds).
        case connected(since: UInt64)
        /// The link ended or the dial failed; a dial is scheduled.
        case waiting
    }

    let serverId: UUID
    let serverName: String
    var isConnected: Bool
    /// The sender of the current dial. Callbacks from any other sender are late
    /// and change nothing.
    var sender: DirectTCPSender
    /// What to dial again.
    var server: TAKServer
    var phase: Phase = .dialing
    var backoff = TAKRedialBackoff()
    /// The scheduled dial while `phase` is `.waiting`.
    var pendingDial: DispatchWorkItem?
    /// Whether this server has answered a ping. Carried to the next sender.
    var answersPings = false

    /// The operator asked for this server again. Returns true when the caller
    /// should dial now: only a link waiting for its scheduled dial is dialed
    /// early. A dial in flight is left alone, and so is a link that is up.
    mutating func wantedAgain(_ latest: TAKServer) -> Bool {
        guard phase == .waiting else { return false }
        pendingDial?.cancel()
        pendingDial = nil
        server = latest
        phase = .dialing
        isConnected = false
        return true
    }

    /// The sender reports its connection is up. False when that is not news:
    /// the sender is not the current one, or the dial already finished.
    mutating func senderUp(_ reporting: DirectTCPSender, now: UInt64) -> Bool {
        guard reporting === sender, phase == .dialing else { return false }
        phase = .connected(since: now)
        isConnected = true
        return true
    }

    /// The sender reports its connection ended, or its dial failed. Returns how
    /// many seconds to wait before dialing again, or nil when this is not news:
    /// a late callback from a sender that was replaced, or a second report from
    /// one that already ended.
    mutating func senderEnded(_ reporting: DirectTCPSender, now: UInt64) -> TimeInterval? {
        guard reporting === sender else { return nil }
        let held: TimeInterval
        switch phase {
        case .waiting:
            return nil
        case .dialing:
            held = 0
        case .connected(let since):
            held = now > since ? TimeInterval(now - since) / 1_000_000_000 : 0
        }
        answersPings = answersPings || reporting.serverAnswersPings
        backoff.connectionEnded(after: held)
        phase = .waiting
        isConnected = false
        return backoff.nextDelay()
    }

    /// The scheduled dial is about to run. False when the entry is no longer
    /// waiting, in which case nothing is dialed.
    mutating func redialDue() -> Bool {
        guard phase == .waiting else { return false }
        pendingDial = nil
        phase = .dialing
        return true
    }
}

class TAKService: ObservableObject {
    // Shared singleton for global access
    static let shared = TAKService()

    /// The single published source of connection status. The legacy
    /// String/Bool/Set projections below are computed off it (or off
    /// serverConnections) so they can never desync from the snapshot —
    /// previously all four were @Published and had to be written in
    /// lockstep at every transition site.
    @Published var connectionState: ConnectionStateSnapshot = .disconnected

    /// True if ANY server is connected (computed off connectionState)
    var isConnected: Bool { connectionState.isConnected }
    /// Human-readable status string (computed off connectionState)
    var connectionStatus: String { connectionState.status }

    @Published var lastError = ""
    @Published var messagesReceived: Int = 0
    @Published var messagesSent: Int = 0
    @Published var cotEvents: [CoTEvent] = []
    @Published var bytesReceived: Int = 0

    // Multi-server connection tracking
    private var serverConnections: [UUID: ServerConnectionState] = [:]
    private let connectionsLock = NSLock()

    /// Liveness timings for the senders made from now on. The defaults are the
    /// real ones; tests shorten them.
    var livenessTiming = TAKLinkLiveness.Timing()

    /// How long a dial may take to come up, for the senders made from now on.
    var connectTimeout: TimeInterval = 15

    /// The record of a server as it is saved right now, or nil when it is not
    /// saved. Asked before every dial: only a saved server that is switched on is
    /// dialed, and it is dialed as saved at that moment, so an edit made while a
    /// dial was waiting is used. Tests replace it so they do not touch the
    /// operator's saved list.
    var serverLookup: (UUID) -> TAKServer? = { id in
        ServerManager.shared.servers.first { $0.id == id }
    }

    /// Every server that is saved and switched on. The foreground check asks it.
    var enabledServers: () -> [TAKServer] = {
        ServerManager.shared.getEnabledServers()
    }

    /// IDs of currently-connected servers, derived from serverConnections
    /// (cached state, refreshed by updateOverallConnectionState's sync
    /// sweep — the same freshness the old stored set had). Views observing
    /// TAKService re-render when connectionState publishes.
    var connectedServerIds: Set<UUID> {
        connectionsLock.lock()
        defer { connectionsLock.unlock() }
        return Set(serverConnections.filter { $0.value.isConnected }.keys)
    }

    // Legacy single-server tracking (for backward compatibility)
    private var currentServerName: String = ""
    private var currentProtocolType: String = ""

    private var connectionHandle: UInt64 = 0
    private var directTCP: DirectTCPSender?  // Legacy single connection (will be deprecated)
    var onCoTReceived: ((CoTEvent) -> Void)?
    var onChatMessageReceived: ((ChatMessage) -> Void)?

    // CoT Event Handler for routing
    private let eventHandler = CoTEventHandler.shared

    /// TAKService is a strict singleton: init() runs omnitak_init(), wires
    /// the CoT event handler, and registers app-lifecycle observers — a
    /// second instance re-runs all of that and creates competing
    /// connection/PPLI state divorced from the `.shared` the UI observes
    /// (the audit found live screens doing exactly this). `private` makes
    /// the compiler enforce `.shared`-only access.
    private init() {
        // Initialize the omnitak library
        let result = omnitak_init()
        if result != 0 {
            print("❌ Failed to initialize omnitak library")
        }

        // Initialize legacy direct TCP sender
        directTCP = DirectTCPSender()

        // Configure the event handler
        eventHandler.configure(takService: self, chatManager: ChatManager.shared)

        // Setup receive handler for legacy connection
        setupReceiveHandler()

        // Setup app lifecycle observers for background handling
        setupLifecycleObservers()
    }

    // MARK: - App Lifecycle Handling (Background Support)

    private func setupLifecycleObservers() {
        #if os(iOS)
        // When app enters background - keep connection alive if possible
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            print("[TAKService] App entered background - maintaining connection")
            self?.handleEnterBackground()
        }

        // When app returns to foreground - verify and reconnect if needed
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            print("[TAKService] App entering foreground - verifying connection")
            self?.handleEnterForeground()
        }

        // When app becomes active
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            print("[TAKService] App became active - checking connection state")
            self?.verifyAndReconnectIfNeeded()
        }
        #endif
    }

    private func handleEnterBackground() {
        // Store current connection state for potential reconnection
        // Keep connections alive - iOS will manage them based on background modes
        print("[TAKService] Background: Connection state = \(isConnected ? "connected" : "disconnected")")
    }

    private func handleEnterForeground() {
        // Schedule verification after brief delay to allow system to stabilize
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.verifyAndReconnectIfNeeded()
        }
    }

    /// Back in the foreground: ask for every server that is saved and switched on,
    /// not only the active one. `connectToServer` leaves a link that is up or being
    /// dialed alone, dials a link that is waiting for its next dial at once, and
    /// dials a switched-on server that has no link. It dials nothing for a server
    /// that is not saved or is switched off.
    func verifyAndReconnectIfNeeded() {
        let wanted = enabledServers()
        if wanted.isEmpty {
            print("[TAKService] No server is switched on - nothing to reconnect")
            return
        }
        if !isConnected {
            print("[TAKService] Not connected after the background - asking for \(wanted.count) server(s) that are switched on")
        }
        for server in wanted {
            connectToServer(server)
        }
    }

    private func setupReceiveHandler() {
        directTCP?.onMessageReceived = { [weak self] xml in
            self?.handleReceivedMessage(xml)
        }

        directTCP?.onConnectionStateChanged = { [weak self] connected in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.updateOverallConnectionState()
            }
        }
    }

    // MARK: - Multi-Server Connection Methods

    /// Check if connected to a specific server
    func isConnectedTo(serverId: UUID) -> Bool {
        connectionsLock.lock()
        defer { connectionsLock.unlock() }
        return serverConnections[serverId]?.isConnected ?? false
    }

    /// Where the link to a server stands, or nil when the operator has not
    /// switched it on. For tests and diagnostics.
    func connectionPhase(of serverId: UUID) -> ServerConnectionState.Phase? {
        connectionsLock.lock()
        defer { connectionsLock.unlock() }
        return serverConnections[serverId]?.phase
    }

    /// The dial that is scheduled for a waiting link, or nil. For tests.
    func scheduledDial(of serverId: UUID) -> DispatchWorkItem? {
        connectionsLock.lock()
        defer { connectionsLock.unlock() }
        return serverConnections[serverId]?.pendingDial
    }

    /// #180 — human-readable name for a connected server, used to tag inbound
    /// CoT with its source ("TAK: <name>") at the ingest point. Falls back to the
    /// single-connection `currentServerName` (host:port) when the id is unknown
    /// (e.g. legacy single-server connect path that has no per-id entry).
    func serverName(for serverId: UUID?) -> String? {
        if let id = serverId {
            connectionsLock.lock()
            let name = serverConnections[id]?.serverName
            connectionsLock.unlock()
            if let name, !name.isEmpty { return name }
        }
        return currentServerName.isEmpty ? nil : currentServerName
    }

    /// Connect to a specific server. This marks it as one the operator wants
    /// connected: from here on a link that drops, or a dial that fails, is dialed
    /// again on a backoff until `disconnectFromServer` or `disconnect` removes it,
    /// or until the server is no longer saved or is switched off.
    ///
    /// Only a server that is saved and switched on is ever dialed, and it is dialed
    /// as it is saved now (`serverLookup`), whatever `server` says. A server that is
    /// not saved, or is switched off, is not dialed, and any link or scheduled dial
    /// for it is let go.
    ///
    /// - A link that is up, or a dial in flight: nothing happens.
    /// - A link waiting for its scheduled dial: the wait is cancelled and it is
    ///   dialed now.
    /// - A server not known yet: a new entry, dialed now.
    func connectToServer(_ server: TAKServer) {
        // Everything below is main-thread state. addServer is called from import
        // and enrollment code that is not always on the main thread.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.connectToServer(server) }
            return
        }

        #if DEBUG
        print("🔌 TAKService.connectToServer() - \(server.name) (\(server.host):\(server.port))")
        #endif

        guard let saved = serverLookup(server.id), saved.enabled else {
            dropUnwanted(server.id, name: server.name)
            return
        }

        connectionsLock.lock()

        if var existing = serverConnections[saved.id] {
            let dialNow = existing.wantedAgain(saved)
            serverConnections[saved.id] = existing
            connectionsLock.unlock()
            if dialNow {
                dial(saved)
            } else {
                #if DEBUG
                print("ℹ️ Already connected or dialing \(saved.name)")
                #endif
            }
            return
        }

        let sender = DirectTCPSender()
        serverConnections[saved.id] = ServerConnectionState(
            serverId: saved.id,
            serverName: saved.name,
            isConnected: false,
            sender: sender,
            server: saved
        )
        connectionsLock.unlock()

        startDial(saved, with: sender)
    }

    /// The server is not saved, or is switched off: dial nothing, and let go of
    /// any link and any scheduled dial for it. Quiet toward the sender: no callback.
    private func dropUnwanted(_ serverId: UUID, name: String) {
        connectionsLock.lock()
        let state = serverConnections.removeValue(forKey: serverId)
        connectionsLock.unlock()

        state?.pendingDial?.cancel()
        state?.sender.disconnect()
        Logger.takNetwork.info("Not dialing \(name, privacy: .public): it is not saved or is switched off")
        if state != nil { updateOverallConnectionState() }
    }

    /// Dial an entry again with a new sender. The old sender is disconnected
    /// (it has already ended, but nothing is left behind if it has not) and the
    /// new one carries over what is known about the server.
    private func dial(_ server: TAKServer) {
        let sender = DirectTCPSender()

        connectionsLock.lock()
        guard var entry = serverConnections[server.id], entry.phase == .dialing else {
            connectionsLock.unlock()
            return
        }
        let old = entry.sender
        sender.serverAnswersPings = entry.answersPings
        entry.sender = sender
        entry.server = server          // what was dialed, as saved now
        serverConnections[server.id] = entry
        connectionsLock.unlock()

        old.disconnect()
        startDial(server, with: sender)
    }

    /// What every sender this service uses is given before it dials: the ping uid
    /// (the device uid plus "-ping") and the timings.
    func prepare(_ sender: DirectTCPSender) {
        let uid = devicePingUID()
        sender.pingUID = { uid }
        sender.livenessTiming = livenessTiming
        sender.connectTimeoutSeconds = connectTimeout
    }

    /// The device uid plus "-ping", read on the main thread whichever thread asks:
    /// PositionBroadcastService is created on first use, and it is UIKit state.
    private func devicePingUID() -> String {
        let read = { PositionBroadcastService.shared.userUID + "-ping" }
        return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    }

    /// Wire up a new sender for `server` and connect it. On the main thread.
    private func startDial(_ server: TAKServer, with sender: DirectTCPSender) {
        let serverId = server.id
        prepare(sender)

        // The handlers hold the sender weakly and do nothing unless the entry
        // for this server still holds this very sender, so a callback that
        // arrives after the sender was replaced or the server switched off
        // changes nothing.
        // Received messages are attributed to their source server (multi-server).
        sender.onMessageReceived = { [weak self, weak sender] xml in
            guard let self = self, let sender = sender, self.entryHolds(sender, serverId: serverId) else { return }
            self.handleReceivedMessage(xml, fromServerId: serverId)
        }

        sender.onConnectionStateChanged = { [weak self, weak sender] connected in
            DispatchQueue.main.async {
                guard let self = self, let sender = sender else { return }
                self.senderReported(connected: connected, sender: sender, serverId: serverId)
            }
        }

        // Connect
        sender.connect(
            host: server.host,
            port: server.port,
            protocolType: server.protocolType,
            useTLS: server.useTLS,
            certificateName: server.certificateName,
            certificatePassword: server.certificatePassword,
            caCertificateName: server.caCertificateName,
            caCertificatePassword: server.caCertificatePassword,
            allowLegacyTLS: server.allowLegacyTLS,
            allowUntrustedTLS: server.allowUntrustedTLS
        ) { [weak self, weak sender] success in
            DispatchQueue.main.async {
                guard let self = self, let sender = sender else { return }
                self.dialFinished(success: success, sender: sender, server: server)
            }
        }
    }

    private func entryHolds(_ sender: DirectTCPSender, serverId: UUID) -> Bool {
        connectionsLock.lock()
        defer { connectionsLock.unlock() }
        return serverConnections[serverId]?.sender === sender
    }

    /// A sender says its connection came up or went down. On the main thread.
    /// A sender goes down once, and a down report from one that is no longer the
    /// entry's sender is ignored. When the entry's own sender goes down, the
    /// next dial is scheduled on the backoff.
    private func senderReported(connected: Bool, sender: DirectTCPSender, serverId: UUID) {
        let now = DispatchTime.now().uptimeNanoseconds

        connectionsLock.lock()
        guard var entry = serverConnections[serverId] else {
            connectionsLock.unlock()
            return
        }
        var wasUp = false
        if case .connected = entry.phase { wasUp = true }

        var delay: TimeInterval?
        var scheduled: DispatchWorkItem?
        let news: Bool
        if connected {
            news = entry.senderUp(sender, now: now)
        } else {
            delay = entry.senderEnded(sender, now: now)
            news = delay != nil
            if delay != nil {
                let item = DispatchWorkItem { [weak self] in self?.redialDue(serverId: serverId) }
                entry.pendingDial = item
                scheduled = item
            }
        }
        if news { serverConnections[serverId] = entry }
        let name = entry.serverName
        connectionsLock.unlock()

        guard news else { return }
        updateOverallConnectionState()

        if connected {
            #if DEBUG
            print("✅ Connected to \(name)")
            #endif
            return
        }
        #if DEBUG
        print("🔌 Disconnected from \(name)")
        #endif

        if let delay = delay, let item = scheduled {
            let reason = sender.endReason ?? "unknown"
            let seconds = Int(delay)
            if wasUp {
                Logger.takNetwork.info("Connection to \(name, privacy: .public) dropped: \(reason, privacy: .public). Dialing again in \(seconds, privacy: .public) s")
            } else {
                Logger.takNetwork.info("Dial to \(name, privacy: .public) failed: \(reason, privacy: .public). Dialing again in \(seconds, privacy: .public) s")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    /// A scheduled dial is due. On the main thread. Checks that the operator has
    /// not switched the server off or deleted it since the dial was scheduled (the
    /// saved record must exist and be switched on), and that the entry is still
    /// there and still waiting. Then dials the record as saved now: an edit made
    /// while the dial was waiting is used.
    private func redialDue(serverId: UUID) {
        guard let saved = serverLookup(serverId), saved.enabled else {
            connectionsLock.lock()
            let name = serverConnections[serverId]?.serverName
            connectionsLock.unlock()
            if let name = name { dropUnwanted(serverId, name: name) }
            return
        }

        connectionsLock.lock()
        guard var entry = serverConnections[serverId], entry.redialDue() else {
            connectionsLock.unlock()
            return
        }
        serverConnections[serverId] = entry
        connectionsLock.unlock()

        dial(saved)
    }

    /// The dial of `sender` finished, with success or not. On the main thread.
    private func dialFinished(success: Bool, sender: DirectTCPSender, server: TAKServer) {
        guard entryHolds(sender, serverId: server.id) else { return }
        updateOverallConnectionState()

        if success {
            // Configure ChatManager and PositionBroadcastService if this is the first connection
            if connectedServerIds.count == 1 {
                ChatManager.shared.setTAKService(self)
                PositionBroadcastService.shared.configure(takService: self, locationManager: LocationManager.shared)
            }
            #if DEBUG
            print("✅ Successfully connected to \(server.name)")
            #endif
        } else {
            // A server that stays down is dialed again and again: don't publish
            // the same text on every retry.
            let message = "Failed to connect to \(server.name)"
            if lastError != message { lastError = message }
            #if DEBUG
            print("❌ Failed to connect to \(server.name)")
            #endif
        }
    }

    /// Disconnect from a specific server, and stop dialing it. Cancels a dial
    /// that is scheduled, so nothing dials a server the operator switched off.
    func disconnectFromServer(serverId: UUID) {
        connectionsLock.lock()
        guard let state = serverConnections[serverId] else {
            connectionsLock.unlock()
            return
        }

        #if DEBUG
        print("🔌 Disconnecting from \(state.serverName)")
        #endif

        state.pendingDial?.cancel()
        state.sender.disconnect()
        serverConnections.removeValue(forKey: serverId)
        connectionsLock.unlock()

        updateOverallConnectionState()
    }

    /// Update the overall connection state based on all server connections
    private func updateOverallConnectionState() {
        connectionsLock.lock()
        // Use actual sender.isConnected state, not cached state
        // This ensures we always have accurate connection status
        var connectedIds = Set<UUID>()
        var serverNames: [String] = []

        for (serverId, state) in serverConnections {
            // Check actual NWConnection state
            let actuallyConnected = state.sender.isConnected

            // Sync cached state if needed
            if state.isConnected != actuallyConnected {
                var updatedState = state
                updatedState.isConnected = actuallyConnected
                serverConnections[serverId] = updatedState
                #if DEBUG
                print("🔄 Synced connection state for '\(state.serverName)': \(state.isConnected) → \(actuallyConnected)")
                #endif
            }

            if actuallyConnected {
                connectedIds.insert(serverId)
                serverNames.append(state.serverName)
            }
        }

        let anyConnected = !connectedIds.isEmpty
        connectionsLock.unlock()

        DispatchQueue.main.async {
            if anyConnected {
                let count = connectedIds.count
                var snapshot = ConnectionStateSnapshot.connected(
                    serverName: serverNames.joined(separator: ", "),
                    protocolType: "Multi"
                )
                snapshot.status = count == 1
                    ? "Connected to \(serverNames.first ?? "server")"
                    : "Connected to \(count) servers"
                self.connectionState = snapshot
            } else {
                self.connectionState = .disconnected
            }

            // Update aggregated bytes received
            self.updateAggregatedStats()
        }
    }

    /// Update aggregated statistics from all connections
    private func updateAggregatedStats() {
        connectionsLock.lock()
        var totalBytes = 0
        for state in serverConnections.values {
            totalBytes += state.sender.bytesReceived
        }
        // Include legacy connection if active
        if let legacyBytes = directTCP?.bytesReceived {
            totalBytes += legacyBytes
        }
        connectionsLock.unlock()

        // Route through the coalesced flush so the published counter has a
        // single writer (this runs on low-rate connection events).
        rawBytesReceived = totalBytes
        scheduleStatsFlush()
    }

    // MARK: - Coalesced receive statistics
    //
    // `messagesReceived` / `bytesReceived` are @Published and observed by the
    // map view (ATAKMapView holds @ObservedObject TAKService). Bumping them on
    // every inbound packet re-evaluated the entire map body per packet — a
    // spurious-invalidation lag source on busy servers, since the counters
    // don't affect what's on the map. We now increment plain backing ints per
    // packet and flush the @Published mirrors at most ~4x/sec. The flush is the
    // SOLE writer of the two published counters so nothing races it.
    private var rawMessagesReceived = 0
    private var rawBytesReceived = 0
    private var statsFlushScheduled = false

    /// Per-packet received-counter bump (main thread; all callers already hop).
    /// `fileprivate` so the C-FFI `cotCallback` (file scope) can call it too.
    fileprivate func incrementMessagesReceived(bytes: Int? = nil) {
        rawMessagesReceived += 1
        if let bytes { rawBytesReceived = bytes }
        scheduleStatsFlush()
    }

    /// Coalesce published-counter updates to ~4x/sec. Idempotent until it fires.
    private func scheduleStatsFlush() {
        guard !statsFlushScheduled else { return }
        statsFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.statsFlushScheduled = false
            if self.messagesReceived != self.rawMessagesReceived { self.messagesReceived = self.rawMessagesReceived }
            if self.bytesReceived != self.rawBytesReceived { self.bytesReceived = self.rawBytesReceived }
        }
    }

    /// Serial queue for CoT parsing. The parser compiles ~12 regular
    /// expressions over the full XML per message; on a busy TAK server that's
    /// dozens of packets/sec. Running it on main blocked the UI (the dominant
    /// source of map lag). Parse off-main here — `CoTEventHandler.handle()`
    /// re-hops to main to commit the @Published mutations, and a *serial*
    /// queue preserves per-packet ordering into that main-queue commit.
    private let cotParseQueue = DispatchQueue(label: "com.omnitak.cotparse", qos: .userInitiated)

    private func handleReceivedMessage(_ xml: String, fromServerId serverId: UUID? = nil) {
        // Coalesced counter bump (see incrementMessagesReceived). Note:
        // `lastMessage` was removed — it stored the entire XML string as
        // @Published on every packet and had zero readers anywhere in the app
        // (pure invalidation waste).
        incrementMessagesReceived(bytes: directTCP?.bytesReceived)

        // Heavy regex parse off the main thread.
        cotParseQueue.async { [weak self] in
            guard let self = self else { return }
            guard let eventType = CoTMessageParser.parse(xml: xml) else {
                #if DEBUG
                print("❌ TAKService: FAILED to parse CoT message! Preview: \(String(xml.prefix(200)))")
                #endif
                return
            }
            // Routes through CoTEventHandler.handle, which dispatches to main.
            self.eventHandler.handle(event: eventType, serverId: serverId)
        }
    }

    deinit {
        disconnect()
        omnitak_shutdown()
    }

    func connect(host: String, port: UInt16, protocolType: String, useTLS: Bool, certificateName: String? = nil, certificatePassword: String? = nil, caCertificateName: String? = nil, caCertificatePassword: String? = nil, allowUntrustedTLS: Bool = false) {
        #if DEBUG
        print("🔌 TAKService.connect() called with host=\(host), port=\(port), protocol=\(protocolType), tls=\(useTLS), cert=\(certificateName ?? "none"), ca=\(caCertificateName ?? "none")")
        #endif

        // Track current connection details
        currentServerName = "\(host):\(port)"
        currentProtocolType = useTLS ? "TLS" : protocolType.uppercased()

        // Use DirectTCPSender for actual network communication
        connectionState = .connecting(serverName: currentServerName)

        // The older single connection pings too, with the same uid as the others.
        // It is not dialed again if it drops.
        if let legacy = directTCP { prepare(legacy) }

        directTCP?.connect(host: host, port: port, protocolType: protocolType, useTLS: useTLS, certificateName: certificateName, certificatePassword: certificatePassword, caCertificateName: caCertificateName, caCertificatePassword: caCertificatePassword, allowUntrustedTLS: allowUntrustedTLS) { [weak self] success in
            DispatchQueue.main.async {
                guard let self = self else { return }

                if success {
                    self.connectionState = .connected(serverName: self.currentServerName, protocolType: self.currentProtocolType)
                    self.lastError = ""
                    #if DEBUG
                    print("✅ DirectTCP Connected to TAK server: \(host):\(port)")
                    #endif

                    // Configure ChatManager with this TAKService so chat can send messages
                    // Note: locationManager is optional - messages will work but without location data
                    ChatManager.shared.setTAKService(self)
                    #if DEBUG
                    print("✅ ChatManager configured with TAKService")
                    #endif

                    // Configure PositionBroadcastService for PLI (Position Location Information)
                    PositionBroadcastService.shared.configure(takService: self, locationManager: LocationManager.shared)
                    #if DEBUG
                    print("✅ PositionBroadcastService configured with TAKService")
                    #endif

                    // Also initialize Rust FFI (for potential future use)
                    var protocolCode: Int32
                    switch protocolType.lowercased() {
                    case "tcp":
                        protocolCode = 0
                    case "udp":
                        protocolCode = 1
                    case "tls":
                        protocolCode = 2
                    case "websocket", "ws":
                        protocolCode = 3
                    default:
                        protocolCode = 0
                    }

                    let hostCStr = host.cString(using: .utf8)!
                    let result = omnitak_connect(
                        hostCStr,
                        port,
                        protocolCode,
                        useTLS ? 1 : 0,
                        nil, nil, nil
                    )

                    if result > 0 {
                        self.connectionHandle = result
                        self.registerCallback()
                        #if DEBUG
                        print("📡 Rust FFI also initialized (connection ID: \(result))")
                        #endif
                    }
                } else {
                    var failed = ConnectionStateSnapshot.disconnected
                    failed.status = "Connection Failed"
                    self.connectionState = failed
                    self.lastError = "Failed to connect to \(host):\(port)"
                    print("❌ Connection failed")
                }
            }
        }
    }

    func disconnect() {
        // Disconnect all multi-server connections
        connectionsLock.lock()
        for state in serverConnections.values {
            state.pendingDial?.cancel()
            state.sender.disconnect()
        }
        serverConnections.removeAll()
        connectionsLock.unlock()

        // Disconnect legacy DirectTCP
        directTCP?.disconnect()

        // Also disconnect Rust FFI
        if connectionHandle > 0 {
            omnitak_unregister_callback(connectionHandle)
            omnitak_disconnect(connectionHandle)
            connectionHandle = 0
        }

        connectionState = .disconnected

        // Stop the auto-PPLI keepalive — no connection, no heartbeat needed
        DispatchQueue.main.async {
            PositionBroadcastService.shared.stopAutoPPLI()
        }

        #if DEBUG
        print("🔌 Disconnected from all TAK servers")
        #endif
    }

    /// Disconnect all servers (alias for disconnect)
    func disconnectAll() {
        disconnect()
    }

    /// Bump the published `messagesSent` counter on the main thread.
    /// `sendCoT` is called from background queues (e.g. the auto-PPLI timer on
    /// `com.omnitak.ppli`); mutating an `@Published` off the main thread emits
    /// "Publishing changes from background threads is not allowed" and can crash
    /// when SwiftUI commits the resulting Core Animation transaction off-main
    /// (EXC_BREAKPOINT in the animation tick queue).
    private func bumpMessagesSent() {
        if Thread.isMainThread {
            messagesSent += 1
        } else {
            DispatchQueue.main.async { [weak self] in self?.messagesSent += 1 }
        }
    }

    /// Send a CoT. When `toServerId` is non-nil, sends ONLY to that server
    /// (used for per-server direct-message routing); nil broadcasts to every
    /// connected server (group / all-chat / position).
    func sendCoT(xml: String, toServerId: UUID? = nil) -> Bool {
        // Send to all connected servers
        // IMPORTANT: Check actual sender.isConnected (NWConnection state) not cached state
        // The cached ServerConnectionState.isConnected can get out of sync
        connectionsLock.lock()
        let allConnections = Array(serverConnections.values)
        // Filter by actual connection state, and by target server when routing a DM.
        let connectedSenders = allConnections
            .filter { $0.sender.isConnected && (toServerId == nil || $0.serverId == toServerId) }
            .map { $0.sender }
        let totalConnections = allConnections.count
        let connectedCount = connectedSenders.count

        // Also check for any state sync issues
        #if DEBUG
        let cachedConnectedCount = allConnections.filter { $0.isConnected }.count
        if cachedConnectedCount != connectedCount {
            print("⚠️ [SEND] State sync issue: cached=\(cachedConnectedCount), actual=\(connectedCount)")
            // Update cached state to match actual state
            for conn in allConnections {
                if conn.isConnected != conn.sender.isConnected {
                    print("  → Server '\(conn.serverName)': cached=\(conn.isConnected), actual=\(conn.sender.isConnected)")
                }
            }
        }
        #endif
        connectionsLock.unlock()

        #if DEBUG
        print("📤 [SEND] Attempting to send CoT - \(connectedCount)/\(totalConnections) server connections available")
        #endif

        guard !connectedSenders.isEmpty else {
            // A DM targeted a specific server that isn't connected — don't
            // silently fall back to the legacy connection (wrong server).
            if toServerId != nil {
                Logger.takNetwork.error("sendCoT: target server not connected; DM not sent")
                return false
            }
            // Fallback to legacy connection
            #if DEBUG
            print("📤 [SEND] No multi-server connections, trying legacy connection...")
            if let tcp = directTCP {
                print("📤 [SEND] Legacy directTCP exists, isConnected: \(tcp.isConnected)")
            } else {
                print("📤 [SEND] Legacy directTCP is nil")
            }
            #endif

            guard let directTCP = directTCP, directTCP.isConnected else {
                Logger.takNetwork.error("sendCoT failed: not connected to any server")
                Logger.takNetwork.debug("isConnected=\(self.isConnected, privacy: .public) connectedServerIds=\(self.connectedServerIds.count, privacy: .public) serverConnections=\(totalConnections, privacy: .public)")
                return false
            }

            if directTCP.send(xml: xml) {
                bumpMessagesSent()
                Logger.takCoT.debug("Sent CoT via legacy connection")
                return true
            } else {
                Logger.takNetwork.error("sendCoT failed via legacy connection")
                return false
            }
        }

        var sentCount = 0
        for sender in connectedSenders {
            if sender.send(xml: xml) {
                sentCount += 1
            }
        }

        if sentCount > 0 {
            bumpMessagesSent()
            Logger.takCoT.debug("Sent CoT to \(sentCount, privacy: .public) server(s)")
            return true
        } else {
            Logger.takNetwork.error("sendCoT failed to all servers")
            return false
        }
    }

    // Send chat message (wrapper for convenience)
    func sendChatMessage(xml: String) -> Bool {
        return sendCoT(xml: xml)
    }

    // MARK: - Waypoint CoT Messages

    /// Send a waypoint as a CoT message
    func sendWaypoint(_ waypoint: Waypoint, staleTime: TimeInterval = 3600) -> Bool {
        let xml = WaypointManager.shared.exportToCoT(waypoint, staleTime: staleTime)
        return sendCoT(xml: xml)
    }

    /// Broadcast a waypoint to the TAK network
    func broadcastWaypoint(
        name: String,
        coordinate: CLLocationCoordinate2D,
        altitude: Double = 0,
        icon: WaypointIcon = .waypoint,
        color: WaypointColor = .blue,
        remarks: String? = nil
    ) -> Bool {
        let waypoint = Waypoint(
            name: name,
            remarks: remarks,
            coordinate: coordinate,
            altitude: altitude,
            icon: icon,
            color: color
        )

        return sendWaypoint(waypoint)
    }

    /// Send a route (series of waypoints) as CoT messages
    func sendRoute(_ route: WaypointRoute) -> Bool {
        let waypoints = WaypointManager.shared.getWaypointsForRoute(route)
        var success = true

        for waypoint in waypoints {
            if !sendWaypoint(waypoint) {
                success = false
            }
        }

        return success
    }

    private func registerCallback() {
        // Create context pointer
        let context = Unmanaged.passUnretained(self).toOpaque()

        // Register callback
        omnitak_register_callback(connectionHandle, cotCallback, context)
    }

    // MARK: - Receive Statistics

    /// Get current receive buffer size (aggregated from all connections)
    func getReceiveBufferSize() -> Int {
        connectionsLock.lock()
        var totalSize = 0
        for state in serverConnections.values {
            totalSize += state.sender.getReceiveBufferSize()
        }
        connectionsLock.unlock()

        // Include legacy connection
        if let legacySize = directTCP?.getReceiveBufferSize() {
            totalSize += legacySize
        }
        return totalSize
    }

    /// Clear the receive buffer on all connections
    func clearReceiveBuffer() {
        connectionsLock.lock()
        for state in serverConnections.values {
            state.sender.clearReceiveBuffer()
        }
        connectionsLock.unlock()

        directTCP?.clearReceiveBuffer()
    }

    /// Get event handler statistics
    func getEventStatistics() -> CoTEventStatistics {
        return eventHandler.getStatistics()
    }

    /// Get active emergency alerts
    func getActiveEmergencies() -> [EmergencyAlert] {
        return eventHandler.activeEmergencies
    }

    /// Reset all statistics
    func resetStatistics() {
        messagesReceived = 0
        messagesSent = 0
        bytesReceived = 0
        // Keep the coalesced backing counters in lockstep, otherwise the next
        // scheduled flush would restore the pre-reset totals.
        rawMessagesReceived = 0
        rawBytesReceived = 0

        // Reset stats on all connections
        connectionsLock.lock()
        for state in serverConnections.values {
            state.sender.resetStatistics()
        }
        connectionsLock.unlock()

        directTCP?.resetStatistics()
        eventHandler.resetStatistics()
    }

    /// Configure notification settings
    func setNotificationsEnabled(_ enabled: Bool) {
        eventHandler.enableNotifications = enabled
    }

    /// Configure emergency alerts
    func setEmergencyAlertsEnabled(_ enabled: Bool) {
        eventHandler.enableEmergencyAlerts = enabled
    }
}

// MARK: - Location Manager Stub removed - use LocationManager from MapViewController.swift

// Global callback function (must be at file scope, not inside class)
private func cotCallback(
    userData: UnsafeMutableRawPointer?,
    connectionId: UInt64,
    cotXml: UnsafePointer<CChar>?
) {
    guard let userData = userData,
          let cotXml = cotXml else {
        return
    }

    // Convert C string to Swift string
    let message = String(cString: cotXml)

    // Get the TAKService instance
    let service = Unmanaged<TAKService>.fromOpaque(userData).takeUnretainedValue()

    // Check if this is a GeoChat message (b-t-f type)
    if message.contains("type=\"b-t-f\"") {
        #if DEBUG
        print("📨 [CHAT DEBUG] Received b-t-f message, attempting to parse...")
        #endif
        if let chatMessage = ChatXMLParser.parseGeoChatMessage(xml: message) {
            DispatchQueue.main.async {
                service.incrementMessagesReceived()
                service.onChatMessageReceived?(chatMessage)
                #if DEBUG
                print("💬 [CHAT DEBUG] Successfully parsed chat message from \(chatMessage.senderCallsign): \(chatMessage.messageText)")
                #endif
            }
        } else {
            #if DEBUG
            print("❌ [CHAT DEBUG] FAILED to parse b-t-f message! Raw XML:")
            print(message)
            print("❌ [CHAT DEBUG] END FAILED MESSAGE")
            #endif
        }
    } else if message.contains("type=\"b-m-p-w\"") || message.contains("<usericon") {
        // Check if this is a waypoint marker (b-m-p-w) or has waypoint metadata
        if let event = parseCoT(xml: message) {
            DispatchQueue.main.async {
                service.incrementMessagesReceived()

                // Import waypoint into WaypointManager
                _ = WaypointManager.shared.importFromCoT(
                    uid: event.uid,
                    type: event.type,
                    coordinate: CLLocationCoordinate2D(latitude: event.point.lat, longitude: event.point.lon),
                    callsign: event.detail.callsign,
                    altitude: event.point.hae,
                    remarks: event.detail.remarks
                )

                #if DEBUG
                print("📍 Received waypoint: \(event.detail.callsign)")
                #endif
            }
        }
    } else {
        // Parse regular CoT message
        if let parsed = parseCoT(xml: message) {
            DispatchQueue.main.async {
                service.incrementMessagesReceived()
                // #137: stamp the receive time the way CoTEventHandler does. This
                // path writes cotEvents itself, so without the stamp the event
                // that lands last would have no age and the contact max age could
                // not hide or remove the contact.
                var event = parsed
                event.receivedAt = Date()
                // Dedup by UID: this Rust-FFI callback path runs alongside the
                // DirectTCP path in legacy connect(), so the same contact can
                // arrive twice. Appending blindly grew cotEvents unbounded with
                // duplicates (a steady map-lag source). Upsert instead, exactly
                // like CoTEventHandler.handlePositionUpdate.
                if let idx = service.cotEvents.firstIndex(where: { $0.uid == event.uid }) {
                    service.cotEvents[idx] = event
                } else {
                    service.cotEvents.append(event)
                }
                ContactMaxAgeMonitor.shared.reportReceived(uid: event.uid)
                service.onCoTReceived?(event)

                // Also parse participant info for chat (skip own echoed PPLI)
                if event.uid != PositionBroadcastService.shared.userUID,
                   let participant = ChatXMLParser.parseParticipantFromPresence(xml: message) {
                    ChatManager.shared.updateParticipant(participant)
                }

                #if DEBUG
                print("📥 Received CoT: \(event.detail.callsign) at (\(event.point.lat), \(event.point.lon))")
                #endif
            }
        }
    }
}

// Enhanced CoT XML Parser
private func parseCoT(xml: String) -> CoTEvent? {
    // Extract UID
    guard let uidRange = xml.range(of: "uid=\"([^\"]+)\"", options: .regularExpression),
          let uid = xml[uidRange].split(separator: "\"").dropFirst().first else {
        return nil
    }

    // Extract type
    guard let typeRange = xml.range(of: "type=\"([^\"]+)\"", options: .regularExpression),
          let type = xml[typeRange].split(separator: "\"").dropFirst().first else {
        return nil
    }

    // Extract point data
    guard let pointRange = xml.range(of: "<point[^>]+>", options: .regularExpression) else {
        return nil
    }

    let pointTag = String(xml[pointRange])

    guard let latStr = extractAttribute("lat", from: pointTag),
          let lonStr = extractAttribute("lon", from: pointTag),
          let lat = Double(latStr),
          let lon = Double(lonStr) else {
        return nil
    }

    let hae = Double(extractAttribute("hae", from: pointTag) ?? "0") ?? 0
    let ce = Double(extractAttribute("ce", from: pointTag) ?? "10") ?? 10
    let le = Double(extractAttribute("le", from: pointTag) ?? "10") ?? 10

    // Extract callsign
    var callsign = String(uid)
    if let callsignRange = xml.range(of: "callsign=\"([^\"]+)\"", options: .regularExpression),
       let extractedCallsign = xml[callsignRange].split(separator: "\"").dropFirst().first {
        callsign = String(extractedCallsign)
    }

    // Extract team
    var team: String? = nil
    if let teamRange = xml.range(of: "<__group[^>]*name=\"([^\"]+)\"", options: .regularExpression),
       let extractedTeam = xml[teamRange].split(separator: "\"").dropFirst().dropFirst().first {
        team = String(extractedTeam)
    }

    // Extract speed from track element
    var speed: Double? = nil
    if let trackRange = xml.range(of: "<track[^>]+>", options: .regularExpression) {
        let trackTag = String(xml[trackRange])
        if let speedStr = extractAttribute("speed", from: trackTag) {
            speed = Double(speedStr)
        }
    }

    // Extract course from track element
    var course: Double? = nil
    if let trackRange = xml.range(of: "<track[^>]+>", options: .regularExpression) {
        let trackTag = String(xml[trackRange])
        if let courseStr = extractAttribute("course", from: trackTag) {
            course = Double(courseStr)
        }
    }

    // Extract remarks
    var remarks: String? = nil
    if let remarksRange = xml.range(of: "<remarks>([^<]+)</remarks>", options: .regularExpression) {
        let remarksMatch = String(xml[remarksRange])
        if let start = remarksMatch.range(of: ">"),
           let end = remarksMatch.range(of: "</") {
            remarks = String(remarksMatch[start.upperBound..<end.lowerBound])
        }
    }

    // Extract battery from status element
    var battery: Int? = nil
    if let statusRange = xml.range(of: "<status[^>]+>", options: .regularExpression) {
        let statusTag = String(xml[statusRange])
        if let batteryStr = extractAttribute("battery", from: statusTag) {
            battery = Int(batteryStr)
        }
    }

    // Extract device from takv element
    var device: String? = nil
    if let takvRange = xml.range(of: "<takv[^>]+>", options: .regularExpression) {
        let takvTag = String(xml[takvRange])
        device = extractAttribute("device", from: takvTag)
    }

    // Extract platform from takv element
    var platform: String? = nil
    if let takvRange = xml.range(of: "<takv[^>]+>", options: .regularExpression) {
        let takvTag = String(xml[takvRange])
        platform = extractAttribute("platform", from: takvTag)
    }

    // Issue #75 — extract the usericon iconset path so received iconset /
    // spot-map markers resolve to the right TAK icon instead of a generic
    // affiliation frame.
    var iconsetPath: String? = nil
    if let iconRange = xml.range(of: "<usericon[^>]+>", options: .regularExpression) {
        iconsetPath = extractAttribute("iconsetpath", from: String(xml[iconRange]))
    }

    // Issue #75 — extract the <color argb> value (spot-map points carry their
    // color here, not in the type). Stored as a signed Int for the registry.
    var argbColor: Int? = nil
    if let colorRange = xml.range(of: "<color[^>]+>", options: .regularExpression),
       let argbStr = extractAttribute("argb", from: String(xml[colorRange])) {
        argbColor = Int(argbStr)
    }

    // #137: the `how` of the <event> tag, read the way CoTMessageParser reads it, so
    // the same report qualifies for the contact max age whichever path parsed it.
    var how: String? = nil
    if let eventRange = xml.range(of: "<event[^>]*>", options: .regularExpression) {
        how = extractAttribute("how", from: String(xml[eventRange]))
    }

    return CoTEvent(
        uid: String(uid),
        type: String(type),
        time: Date(),
        point: CoTPoint(lat: lat, lon: lon, hae: hae, ce: ce, le: le),
        detail: CoTDetail(
            callsign: callsign,
            team: team,
            teamRole: nil,
            speed: speed,
            course: course,
            remarks: remarks,
            battery: battery,
            device: device,
            platform: platform,
            iconsetPath: iconsetPath,
            argbColor: argbColor
        ),
        how: how
    )
}

private func extractAttribute(_ name: String, from xml: String) -> String? {
    guard let range = xml.range(of: "\(name)=\"([^\"]+)\"", options: .regularExpression) else {
        return nil
    }
    let parts = xml[range].split(separator: "\"")
    return parts.count > 1 ? String(parts[1]) : nil
}
