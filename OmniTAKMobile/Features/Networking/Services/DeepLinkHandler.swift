//
//  DeepLinkHandler.swift
//  OmniTAKMobile
//
//  Handles TAK deep links for enrollment (QR code scanning / ATAK links)
//  URL format: tak://com.atakmap.app/enroll?host=server.io&username=user&token=JWT
//

import Foundation
import Combine

// MARK: - Deep Link Types

enum TAKDeepLink {
    case enrollment(EnrollmentDeepLink)
    case passwordEnrollment(PasswordEnrollmentDeepLink)
    case connect(ConnectDeepLink)
    case configProfile(ConfigProfile)
    case unknown(URL)

    static func parse(url: URL) -> TAKDeepLink? {
        // Accept tak:// (our scheme), plus atak:// / omnitak:// so a single
        // QR/link onboards both iOS and Android (Android registers atak/omnitak).
        guard let scheme = url.scheme?.lowercased(),
              scheme == "tak" || scheme == "atak" || scheme == "omnitak" else { return nil }

        // omnitak://profile?d=<payload> — config profile QR
        if scheme == "omnitak", url.host?.lowercased() == "profile" {
            if let profile = try? ProfileQRCodec.decode(url: url) {
                return .configProfile(profile)
            }
            return .unknown(url)
        }

        let path = url.path.lowercased()
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let hasToken = queryItems.contains { $0.name.lowercased() == "token" && $0.value != nil }
        let hasPassword = queryItems.contains {
            ($0.name.lowercased() == "password" || $0.name.lowercased() == "pw") && !($0.value ?? "").isEmpty
        }

        // Path contains "enroll" AND has a token → the standard ATAK / TAK
        // Server / ArgusTAK enrollment deep link:
        //   tak://com.atakmap.app/enroll?host=&username=&token=
        // (also covers OpenTAKServer's token form). Driven via CSREnrollment.
        if path.contains("enroll") && hasToken {
            if let enrollment = EnrollmentDeepLink.parse(url: url) {
                return .enrollment(enrollment)
            }
        }

        // Username + password → CSR auto-enroll (standard TAK Server quick connect).
        // This is the "easy connect" path for username/password servers: scan a QR
        // and the app enrolls a client cert, then connects — no manual form.
        if hasPassword {
            if let pwEnroll = PasswordEnrollmentDeepLink.parse(url: url) {
                return .passwordEnrollment(pwEnroll)
            }
        }

        // Otherwise try simple connect (host + optional port/protocol)
        if let connect = ConnectDeepLink.parse(url: url) {
            return .connect(connect)
        }

        return .unknown(url)
    }
}

// MARK: - Simple Connect Deep Link (TCP/UDP without auth)

struct ConnectDeepLink {
    let host: String
    let port: Int
    let protocolType: String  // tcp, udp, ssl
    let name: String?

    static func parse(url: URL) -> ConnectDeepLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let queryItems = components.queryItems ?? []
        var params: [String: String] = [:]

        for item in queryItems {
            if let value = item.value {
                params[item.name.lowercased()] = value
            }
        }

        // Host is required
        guard let host = params["host"] else {
            print("[DeepLink] Connect: Missing required 'host' parameter")
            return nil
        }

        // Port defaults to 8087 for TCP (common TAK default)
        let port = params["port"].flatMap { Int($0) } ?? 8087

        // Protocol defaults to TCP
        let protocolType = params["protocol"]?.lowercased() ?? "tcp"

        // Optional friendly name
        let name = params["name"]

        return ConnectDeepLink(
            host: host,
            port: port,
            protocolType: protocolType,
            name: name
        )
    }
}

// MARK: - Enrollment Deep Link
//
// The standard ATAK enrollment deep link / QR:
//   tak://com.atakmap.app/enroll?host=<host>[:port]&username=<u>&token=<t>[&callsign=<c>]
// The host is frequently URL-encoded, e.g. host=argustak.com%3A8089 (the
// %3A is a ':' separating host:port). URLComponents percent-decodes query
// values for us, so we split any embedded ":port" off the host here and
// surface a bare `host` plus the embedded `port`. The one-time `token` is
// the CSR-enrollment credential — TAK servers (and ATAK itself) Basic-auth
// the signClient call with username + this token, so downstream it is used
// as the password to the standard CSREnrollmentService flow.
//
// The optional `callsign` names the operator. Once the enrollment has
// succeeded it becomes the operator's callsign (DeepLinkHandler.processEnrollment);
// a link without it changes nothing. Android reads the same parameter.

struct EnrollmentDeepLink {
    let host: String          // bare hostname (any embedded :port stripped)
    let username: String
    let token: String
    let port: Int?            // streaming port — from host:port or &port=
    let enrollmentPort: Int?  // CSR enrollment port — from &enrollmentport=
    var apiPort: Int? = nil   // Marti/Mission REST port — from &apiport= (#126)
    var callsign: String? = nil  // the operator's callsign, from &callsign=, already through sanitizeCallsign

    /// `apiPort` as the port a server record stores: nil when the link gave none, or a
    /// number that is not a port (`apiport=70000`; `UInt16(70000)` would trap).
    var secureAPIPort: UInt16? { apiPort.flatMap { UInt16(exactly: $0) } }

    static func parse(url: URL) -> EnrollmentDeepLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let queryItems = components.queryItems ?? []
        var params: [String: String] = [:]

        for item in queryItems {
            if let value = item.value {
                params[item.name.lowercased()] = value
            }
        }

        // Required parameters
        guard let rawHost = params["host"],
              let username = params["username"],
              let token = params["token"],
              !rawHost.isEmpty, !username.isEmpty, !token.isEmpty else {
            print("[DeepLink] Missing required parameters: host, username, or token")
            return nil
        }

        // Split host:port (host may arrive URL-encoded as "host%3Aport",
        // already decoded to "host:port" by URLComponents).
        let (bareHost, embeddedPort) = splitHostPort(rawHost)

        // Explicit &port= wins over a port embedded in the host string.
        let port = params["port"].flatMap { Int($0) } ?? embeddedPort
        let enrollmentPort = (params["enrollmentport"] ?? params["enrollport"]).flatMap { Int($0) }
        let apiPort = (params["apiport"] ?? params["martiport"] ?? params["secureapiport"]).flatMap { Int($0) }
        let callsign = sanitizeCallsign(androidQueryValue("callsign", in: components))

        return EnrollmentDeepLink(
            host: bareHost,
            username: username,
            token: token,
            port: port,
            enrollmentPort: enrollmentPort,
            apiPort: apiPort,
            callsign: callsign
        )
    }

    /// The longest callsign a link may set, in characters.
    static let maxCallsignLength = 40

    /// The callsign a link may set, cleaned the way Android cleans it so one QR gives one name on
    /// both platforms: control characters (U+0000...U+001F and U+007F...U+009F, the set Kotlin's
    /// `Char.isISOControl()` names) are dropped, outer whitespace is trimmed, at most
    /// `maxCallsignLength` characters are kept, and the cut is trimmed again. nil when the link
    /// gave none or nothing is left.
    static func sanitizeCallsign(_ raw: String?) -> String? {
        guard let raw = raw else { return nil }
        let printable = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !isISOControl($0) }))
        let trimmed = printable.trimmingCharacters(in: .whitespacesAndNewlines)
        let capped = String(trimmed.prefix(maxCallsignLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        return capped.isEmpty ? nil : capped
    }

    private static func isISOControl(_ scalar: Unicode.Scalar) -> Bool {
        (0x00...0x1F).contains(scalar.value) || (0x7F...0x9F).contains(scalar.value)
    }

    /// The first query parameter called `name`, read the way Android's `Uri.getQueryParameter`
    /// reads it: `+` is a space, then percent escapes are decoded. `URLComponents.queryItems`
    /// leaves a `+` alone, so reading the value from there would give one QR two callsigns. A value
    /// that cannot be decoded (bytes that are not UTF-8, a stray `%`) is nil here, where Android
    /// keeps it with replacement characters in it.
    private static func androidQueryValue(_ name: String, in components: URLComponents) -> String? {
        guard let item = components.percentEncodedQueryItems?.first(where: { $0.name.lowercased() == name }),
              let encoded = item.value else { return nil }
        return encoded.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }

    /// Split a "host" or "host:port" string into its components. Tolerates a
    /// stray scheme prefix and a trailing path. Returns the bare host (no
    /// brackets around an IPv6 literal) and the parsed port (nil when none /
    /// unparseable). Shares `TAKServerAddress` with the manual enrollment form
    /// so a bare IPv6 host like "fd00::10" is not split on its last colon.
    static func splitHostPort(_ raw: String) -> (host: String, port: Int?) {
        let address = TAKServerAddress(parsing: raw)
        return (address.host, address.port)
    }
}

// MARK: - Password Enrollment Deep Link (standard TAK CSR auto-enroll)

struct PasswordEnrollmentDeepLink {
    let host: String
    let username: String
    let password: String
    let port: Int?            // streaming port, default 8089
    let enrollmentPort: Int?  // CSR enrollment port, default 8446
    var apiPort: Int? = nil   // Marti/Mission REST port, default 8443 (#126)
    let trustSelfSigned: Bool // default true (accepts any cert during enrollment)
    let name: String?

    /// `apiPort` as the port a server record stores: nil when the link gave none, or a
    /// number that is not a port (`apiport=70000`; `UInt16(70000)` would trap).
    var secureAPIPort: UInt16? { apiPort.flatMap { UInt16(exactly: $0) } }

    static func parse(url: URL) -> PasswordEnrollmentDeepLink? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var params: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value {
                params[item.name.lowercased()] = value
            }
        }

        guard let host = params["host"],
              let username = params["username"] ?? params["user"],
              let password = params["password"] ?? params["pw"],
              !host.isEmpty, !username.isEmpty, !password.isEmpty else {
            print("[DeepLink] Password enroll: missing host, username, or password")
            return nil
        }

        let port = (params["port"]).flatMap { Int($0) }
        let enrollmentPort = (params["enrollmentport"] ?? params["enrollport"]).flatMap { Int($0) }
        let apiPort = (params["apiport"] ?? params["martiport"] ?? params["secureapiport"]).flatMap { Int($0) }
        // Default to trust-all during enrollment so it works for both
        // self-signed and publicly-trusted (Let's Encrypt) endpoints.
        // Override with trust=ca / trustselfsigned=false for strict CA validation.
        let trustRaw = (params["trustselfsigned"] ?? params["trust"])?.lowercased()
        let trustSelfSigned: Bool
        switch trustRaw {
        case "false", "ca", "system", "0", "no": trustSelfSigned = false
        default: trustSelfSigned = true
        }

        return PasswordEnrollmentDeepLink(
            host: host,
            username: username,
            password: password,
            port: port,
            enrollmentPort: enrollmentPort,
            apiPort: apiPort,
            trustSelfSigned: trustSelfSigned,
            name: params["name"]
        )
    }
}

// MARK: - Deep Link Handler

class DeepLinkHandler: ObservableObject {
    static let shared = DeepLinkHandler()

    @Published var isProcessing = false
    @Published var lastError: String?
    @Published var showEnrollmentSuccess = false
    @Published var enrolledServerName: String?

    /// The callsign the enrollment link gave, once it has been set on the operator. nil for a link
    /// that gave none, while a new link is being processed, and after a failure.
    @Published var enrolledCallsign: String?

    /// Non-nil while a config-profile deep link is awaiting user confirmation
    /// (mirroring the scanner path: show ProfileImportPreviewView, apply only
    /// on confirm). Set by processConfigProfile; cleared by confirmPendingProfile.
    @Published var pendingDeepLinkProfile: ConfigProfile?

    // CSREnrollmentService owns its own (untrusted-bootstrapping) URLSession,
    // so both the token-enroll and password-enroll deep-link paths reuse it.
    private static let csrEnrollmentService = CSREnrollmentService()

    /// What both enroll paths call to enroll. The real service until a test replaces it, so that
    /// the success and failure paths can be driven without a network.
    var enrollWithCSR: (CSREnrollmentConfiguration) async throws -> TAKServer = { config in
        try await DeepLinkHandler.csrEnrollmentService.enrollWithCSR(config: config)
    }

    /// What the success overlay says: the server, and the callsign when the link set one.
    var enrollmentSuccessMessage: String {
        let server = enrolledServerName ?? "server"
        guard let callsign = enrolledCallsign else { return "Connected to \(server)!" }
        return "Connected to \(server) as \(callsign)!"
    }

    // MARK: - Handle Incoming URL

    func handleURL(_ url: URL) {
        print("[DeepLink] Received URL: \(url.absoluteString)")

        guard let deepLink = TAKDeepLink.parse(url: url) else {
            print("[DeepLink] Could not parse URL")
            lastError = "Invalid TAK URL"
            return
        }

        switch deepLink {
        case .enrollment(let enrollmentLink):
            Task {
                await processEnrollment(enrollmentLink)
            }
        case .passwordEnrollment(let pwLink):
            Task {
                await processPasswordEnrollment(pwLink)
            }
        case .connect(let connectLink):
            processSimpleConnect(connectLink)
        case .configProfile(let profile):
            processConfigProfile(profile)
        case .unknown(let unknownURL):
            print("[DeepLink] Unknown deep link type: \(unknownURL)")
            lastError = "Unknown link type"
        }
    }

    // MARK: - Password CSR Enrollment (standard TAK quick connect)

    private func processPasswordEnrollment(_ link: PasswordEnrollmentDeepLink) async {
        await MainActor.run {
            isProcessing = true
            lastError = nil
        }

        print("[DeepLink] Starting password CSR enrollment for \(link.username)@\(link.host)")

        let config = CSREnrollmentConfiguration(
            serverHost: link.host,
            serverPort: link.port ?? 8089,
            enrollmentPort: link.enrollmentPort ?? 8446,
            username: link.username,
            password: link.password,
            useSSL: true,
            trustSelfSignedCerts: link.trustSelfSigned,
            secureAPIPort: link.secureAPIPort  // #126
        )

        do {
            // enrollWithCSR performs the full CSR flow, saves the server (or updates
            // the record already saved for that address), makes it the active one
            // and dials it once, pinned to the CA chain it enrolled so the server
            // certificate is validated, not blindly accepted. A server that was
            // already saved is dialed again with its new certificate. Nothing is
            // dialed here: the older TAKService.connect() opened a second connection
            // to the same server (#156).
            let server = try await enrollWithCSR(config)

            await MainActor.run {
                isProcessing = false
                enrolledServerName = server.name
                enrolledCallsign = nil  // this link has no callsign; the overlay must not show an older one
                showEnrollmentSuccess = true
                print("[DeepLink] ✅ Password enrollment successful: \(server.name)")
            }
        } catch {
            await MainActor.run {
                isProcessing = false
                lastError = error.localizedDescription
                print("[DeepLink] ❌ Password enrollment failed: \(error)")
            }
        }
    }

    // MARK: - Config Profile Import

    /// Stage the profile for user confirmation — identical to the scanner path.
    /// The app's root view observes `pendingDeepLinkProfile` and presents
    /// ProfileImportPreviewView; call `confirmPendingProfile(_:confirmed:)`
    /// from the preview's onConfirm callback.
    private func processConfigProfile(_ profile: ConfigProfile) {
        print("[DeepLink] Staging config profile for confirmation: \(profile.name)")
        pendingDeepLinkProfile = profile
    }

    /// Called by the confirmation UI (ProfileImportPreviewView's onConfirm).
    /// If confirmed, stores and applies the profile; either way clears the pending state.
    func confirmPendingProfile(_ profile: ConfigProfile, confirmed: Bool) {
        pendingDeepLinkProfile = nil
        guard confirmed else { return }
        ProfileStore.shared.addProfile(profile)
        ProfileStore.shared.apply(profile)
        enrolledServerName = profile.name
        enrolledCallsign = nil
        showEnrollmentSuccess = true
        print("[DeepLink] ✅ Config profile '\(profile.name)' imported and applied")
    }

    // MARK: - Simple TCP/UDP Connect (No Auth)

    private func processSimpleConnect(_ connect: ConnectDeepLink) {
        print("[DeepLink] Simple connect: \(connect.host):\(connect.port) via \(connect.protocolType)")

        // A link can say any number, and UInt16(_:) traps on one that is not a
        // port (port=70000). Refuse it before a record is built (#177).
        guard let port = TAKPort.validated(connect.port) else {
            lastError = "Invalid link: \(TAKPort.rejection(connect.port))"
            print("[DeepLink] Simple connect refused: \(TAKPort.rejection(connect.port))")
            return
        }

        isProcessing = true
        lastError = nil

        // Create server config
        let serverName = connect.name ?? "\(connect.host):\(port)"
        let useTLS = connect.protocolType == "ssl" || connect.protocolType == "tls"

        let server = TAKServer(
            id: UUID(),
            name: serverName,
            host: connect.host,
            port: port,
            protocolType: connect.protocolType,
            useTLS: useTLS,
            isDefault: false,
            enabled: true,
            certificateName: nil,  // No cert for simple TCP
            certificatePassword: nil
        )

        // Add the server, or find the record already saved for that address, make
        // it the active one and switch it on if it was off. The saved record is the
        // one to dial: addServer returns an existing record when the address is
        // already saved, and its id is not the id of the record built above.
        let saved = ServerManager.shared.addAndSwitchOn(server)

        // Dial it once, through the same path as every other server. addServer has
        // already dialed a new server that is switched on, and connectToServer
        // leaves a dial in flight alone. The older TAKService.connect() opened a
        // second connection to the same server (#156).
        TAKService.shared.connectToServer(saved)

        isProcessing = false
        enrolledServerName = serverName
        enrolledCallsign = nil
        showEnrollmentSuccess = true

        print("[DeepLink] ✅ Connected to \(serverName) via \(connect.protocolType.uppercased())")
    }

    // MARK: - Token-Based Enrollment (standard ATAK enrollment QR)
    //
    // tak://com.atakmap.app/enroll?host=&username=&token= → drive the SAME
    // CSREnrollmentService used by the manual "Quick Connect" form, which saves
    // the server and dials it once, exactly as SimpleEnrollView relies on.
    // The one-time `token` is supplied as the Basic-auth password to the
    // signClient endpoint (this is how ATAK / TAK Server enroll).

    private func processEnrollment(_ enrollment: EnrollmentDeepLink) async {
        await MainActor.run {
            isProcessing = true
            lastError = nil
            // The callsign of the link before is not this link's.
            enrolledCallsign = nil
        }

        // Streaming (CoT) port: explicit value or the TAK SSL default 8089.
        // Enrollment (CSR signClient) port: explicit value or the TAK
        // default 8446 — distinct from the streaming port. NOTE: ArgusTAK
        // and other reverse-proxied deployments sometimes terminate the
        // enrollment API on the same 8089 host:port; if 8446 fails on device,
        // an &enrollmentport= override (or a future host probe) is the lever.
        let streamingPort = enrollment.port ?? 8089
        let enrollPort = enrollment.enrollmentPort ?? 8446

        print("[DeepLink] CSR enrollment for \(enrollment.username)@\(enrollment.host) " +
              "(stream \(streamingPort), enroll \(enrollPort))")

        let config = CSREnrollmentConfiguration(
            serverHost: enrollment.host,
            serverPort: streamingPort,
            enrollmentPort: enrollPort,
            username: enrollment.username,
            password: enrollment.token,
            useSSL: true,
            // Bootstrap trust from the server during enrollment so both
            // self-signed and publicly-trusted (Let's Encrypt) endpoints work;
            // the resulting stream is still pinned to the enrolled CA chain.
            trustSelfSignedCerts: true,
            secureAPIPort: enrollment.secureAPIPort  // #126
        )

        do {
            // enrollWithCSR runs the full CSR flow, saves the server (or updates
            // the record already saved for that address), makes it the active one
            // and dials it once, validating against the CA chain it enrolled. A
            // server that was already saved is dialed again with its new
            // certificate. Nothing is dialed here (#156).
            let server = try await enrollWithCSR(config)

            await MainActor.run {
                isProcessing = false
                enrolledServerName = server.name
                // The callsign is applied only now that the enrollment has gone through: a link that
                // fails leaves the operator's callsign as it was, and a link without one leaves it alone.
                if let callsign = enrollment.callsign {
                    PositionBroadcastService.shared.userCallsign = callsign
                }
                enrolledCallsign = enrollment.callsign
                showEnrollmentSuccess = true
                print("[DeepLink] ✅ Enrollment successful: \(server.name)")
            }

        } catch {
            await MainActor.run {
                isProcessing = false
                lastError = error.localizedDescription
                print("[DeepLink] ❌ Enrollment failed: \(error)")
            }
        }
    }
}

