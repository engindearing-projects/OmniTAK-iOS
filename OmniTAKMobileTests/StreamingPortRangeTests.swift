//
//  StreamingPortRangeTests.swift
//  OmniTAKMobileTests
//
//  #177: a streaming port that is not a port (port=70000, port=0, port=-1) in an
//  enrollment or connect link, a QR code, a data package or the Quick Connect
//  form. UInt16(70000) traps, and in the enrollment paths it ran after the
//  certificate had been stored. One validator (TAKPort) says what a port is, and
//  every path that builds a server record from a number someone typed or linked
//  refuses a bad one first, before it sends or stores anything.
//
//  Where a path talks to a server, the test points it at a loopback listener
//  that counts connections: a refused port must leave the count at zero, and a
//  good port must reach it, so the zero means something.
//

import Network
import XCTest
@testable import OmniTAK

// MARK: - The validator

final class TAKPortTests: XCTestCase {

    func testAPortIsOneThroughSixtyFiveThousandFiveHundredThirtyFive() {
        for value in [1, 80, 8087, 8089, 8446, 65535] {
            XCTAssertTrue(TAKPort.isValid(value), "\(value)")
            XCTAssertEqual(TAKPort.validated(value), UInt16(value), "\(value)")
        }
    }

    func testANumberThatIsNotAPortIsRefusedNotTrapped() {
        // UInt16(70000) and UInt16(-1) trap; validated(_:) answers nil instead.
        for value in [70000, 65536, 100_000, 0, -1, -8089, Int.max, Int.min] {
            XCTAssertFalse(TAKPort.isValid(value), "\(value)")
            XCTAssertNil(TAKPort.validated(value), "\(value)")
        }
    }

    func testTheEdgesOfTheRange() {
        XCTAssertNil(TAKPort.validated(0))
        XCTAssertEqual(TAKPort.validated(1), 1)
        XCTAssertEqual(TAKPort.validated(65535), 65535)
        XCTAssertNil(TAKPort.validated(65536))
    }

    func testTheServerValidatorAsksTheSameQuestion() {
        let validator = ServerValidator.shared
        for value in [70000, 0, -1] {
            let result = validator.validateServerConfig(host: "tak.example.com", port: value, useTLS: true, isEnrollment: false)
            XCTAssertEqual(result.primaryIssue?.code, .invalidPort, "\(value)")
        }
        let edge = validator.validateServerConfig(host: "tak.example.com", port: 65535, useTLS: true, isEnrollment: false)
        XCTAssertNotEqual(edge.primaryIssue?.code, .invalidPort)
    }

    func testTheRejectionNamesTheNumberAndTheRange() {
        let text = TAKPort.rejection(70000)
        XCTAssertTrue(text.contains("70000"))
        XCTAssertTrue(text.contains("1") && text.contains("65535"))
    }
}

// MARK: - CSR enrollment

final class CSREnrollmentPortRangeTests: XCTestCase {

    private var listener: LoopbackTAKServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Stands in for the enrollment server: accepts a connection and closes it
        // at once, so a request that is made fails fast instead of waiting.
        listener = LoopbackTAKServer()
        try listener.start()
        listener.closeNewConnectionsAtOnce = true
    }

    override func tearDown() {
        listener?.stop()
        listener = nil
        super.tearDown()
    }

    private func config(streamingPort: Int, enrollmentPort: Int? = nil) -> CSREnrollmentConfiguration {
        CSREnrollmentConfiguration(
            serverHost: "127.0.0.1",
            serverPort: streamingPort,
            enrollmentPort: enrollmentPort ?? Int(listener.port),
            username: "operator",
            password: "secret",
            useSSL: true,
            trustSelfSignedCerts: true
        )
    }

    /// True for the error `enrollWithCSR` and `makeServer` give a port that is
    /// not a port. Other configuration errors (a server that cannot be reached)
    /// carry other text.
    private func isPortRefusal(_ error: Error) -> Bool {
        if case CSREnrollmentError.configurationError(let details) = error {
            return details.contains("Invalid streaming port")
        }
        return false
    }

    // MARK: makeServer

    func testMakeServerThrowsForAPortThatIsNotAPort() {
        for bad in [70000, 65536, 0, -1] {
            XCTAssertThrowsError(try config(streamingPort: bad).makeServer(), "port \(bad)") { error in
                XCTAssertTrue(self.isPortRefusal(error), "port \(bad): \(error)")
                XCTAssertTrue(error.localizedDescription.contains("\(bad)"), "the message names the number")
            }
        }
    }

    func testMakeServerKeepsAPortAtTheEdgesOfTheRange() throws {
        XCTAssertEqual(try config(streamingPort: 65535).makeServer().port, 65535)
        XCTAssertEqual(try config(streamingPort: 1).makeServer().port, 1)
        XCTAssertEqual(try config(streamingPort: 8089).makeServer().port, 8089)
    }

    // MARK: enrollWithCSR

    func testEnrollWithCSRRefusesAPortThatIsNotAPortBeforeAnythingIsSent() async throws {
        let service = CSREnrollmentService()
        let savedBefore = ServerManager.shared.servers

        for bad in [70000, 65536, 0, -1] {
            do {
                _ = try await service.enrollWithCSR(config: config(streamingPort: bad))
                XCTFail("port \(bad) was accepted")
            } catch {
                XCTAssertTrue(isPortRefusal(error), "port \(bad): \(error)")
                XCTAssertTrue(error.localizedDescription.contains("\(bad)"), "the message names the number")
            }
        }

        // The listener would have counted the configuration request, the first
        // thing enrollment sends.
        observe(for: 0.3)   // a window for a request that must not be made
        XCTAssertEqual(listener.acceptedCount, 0, "nothing was sent to the server")
        XCTAssertEqual(ServerManager.shared.servers, savedBefore, "no server record was saved")
    }

    func testTheQuickConnectFormsPathRefusesItTheSameWay() async throws {
        // SimpleEnrollView calls CSREnrollmentService.enroll(...) with the Server
        // Port field as an Int. It checks no port itself.
        do {
            _ = try await CSREnrollmentService().enroll(
                server: "127.0.0.1", port: 70000, enrollmentPort: Int(listener.port),
                username: "operator", password: "secret"
            )
            XCTFail("port 70000 was accepted")
        } catch {
            XCTAssertTrue(isPortRefusal(error), "\(error)")
        }
        observe(for: 0.3)
        XCTAssertEqual(listener.acceptedCount, 0, "nothing was sent to the server")
    }

    func testAGoodStreamingPortGoesOnToTheEnrollmentRequest() async throws {
        // The control: a port that is a port is not refused, and the request
        // reaches the server (which closes the connection, so it fails there).
        do {
            _ = try await CSREnrollmentService().enrollWithCSR(config: config(streamingPort: 65535))
            XCTFail("the listener cannot have enrolled anyone")
        } catch {
            XCTAssertFalse(isPortRefusal(error), "port 65535 is a port: \(error)")
        }
        waitUntil("the enrollment request to reach the server") { listener.acceptedCount >= 1 }
    }
}

// MARK: - Connect and enrollment links

@MainActor
final class DeepLinkPortRangeTests: XCTestCase {

    private var listener: LoopbackTAKServer!
    private var handler: DeepLinkHandler { DeepLinkHandler.shared }

    override func setUpWithError() throws {
        try super.setUpWithError()
        listener = LoopbackTAKServer()
        try listener.start()
        listener.closeNewConnectionsAtOnce = true
        handler.lastError = nil
        handler.showEnrollmentSuccess = false
        handler.enrolledServerName = nil
    }

    override func tearDown() {
        listener?.stop()
        listener = nil
        handler.lastError = nil
        super.tearDown()
    }

    func testAConnectLinkWithAPortThatIsNotAPortIsRefused() throws {
        let savedBefore = ServerManager.shared.servers

        for bad in ["70000", "65536", "0", "-1"] {
            handler.lastError = nil
            handler.handleURL(try XCTUnwrap(URL(string: "tak://com.atakmap.app/connect?host=203.0.113.9&port=\(bad)")))

            let message = try XCTUnwrap(handler.lastError, "port=\(bad) was not refused")
            XCTAssertTrue(message.contains(bad), "the message names the number: \(message)")
            XCTAssertFalse(handler.isProcessing, "port=\(bad)")
            XCTAssertFalse(handler.showEnrollmentSuccess, "port=\(bad)")
        }
        XCTAssertEqual(ServerManager.shared.servers, savedBefore, "no server record was built or saved")
    }

    func testEnrollmentLinksWithAPortThatIsNotAPortAreRefusedBeforeAnythingIsSent() async throws {
        let savedBefore = ServerManager.shared.servers
        let links = [
            // The ATAK-standard token link.
            "tak://com.atakmap.app/enroll?host=127.0.0.1&username=u&token=t&port=70000&enrollmentport=\(listener.port)",
            // The OmniTAK username and password link.
            "tak://enroll?host=127.0.0.1&username=u&password=p&port=-1&enrollmentport=\(listener.port)",
            "tak://enroll?host=127.0.0.1&username=u&password=p&port=0&enrollmentport=\(listener.port)",
        ]

        for link in links {
            handler.lastError = nil
            handler.handleURL(try XCTUnwrap(URL(string: link)))

            let refusal = await waitForLastError()
            let message = try XCTUnwrap(refusal, "the link was not refused: \(link)")
            XCTAssertTrue(message.contains("Invalid streaming port"), message)
            XCTAssertFalse(handler.isProcessing, link)
            XCTAssertFalse(handler.showEnrollmentSuccess, link)
        }

        try await Task.sleep(nanoseconds: 300_000_000)   // a window for a request that must not be made
        XCTAssertEqual(listener.acceptedCount, 0, "nothing was sent to the server")
        XCTAssertEqual(ServerManager.shared.servers, savedBefore, "no server record was saved")
    }

    /// The error an enrollment link ends in. The handler enrolls in a task that
    /// hops to the main actor to report, so this waits with `Task.sleep`, which
    /// lets that run; a blocking wait would hold the main actor and never see it.
    private func waitForLastError(timeout: TimeInterval = 8) async -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while handler.lastError == nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return handler.lastError
    }
}

// MARK: - p12 enrollment link and the manual form

@MainActor
final class CertificateEnrollmentPortRangeTests: XCTestCase {

    private var listener: LoopbackTAKServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        listener = LoopbackTAKServer()
        try listener.start()
        listener.closeNewConnectionsAtOnce = true
    }

    override func tearDown() {
        listener?.stop()
        listener = nil
        super.tearDown()
    }

    private func link(port: Int) -> String {
        "tak://enroll?server=127.0.0.1&port=\(port)"
            + "&truststore=https://127.0.0.1:\(listener.port)/truststore.p12"
            + "&usercert=https://127.0.0.1:\(listener.port)/user.p12"
    }

    func testAP12LinkWithAPortThatIsNotAPortIsRefusedBeforeAnythingIsDownloaded() async throws {
        let service = CertificateEnrollmentService()

        for bad in [70000, 65536, 0, -1] {
            do {
                _ = try await service.enrollFromQRCode(link(port: bad), password: "atakatak")
                XCTFail("port \(bad) was accepted")
            } catch EnrollmentError.invalidPort(let port) {
                XCTAssertEqual(port, bad)
            } catch {
                XCTFail("port \(bad): \(error)")
            }
            XCTAssertEqual(service.progress, .failed(TAKPort.rejection(bad)), "the enrollment view shows this")
        }

        observe(for: 0.3)   // a window for a request that must not be made
        XCTAssertEqual(listener.acceptedCount, 0, "nothing was downloaded")
    }

    func testTheManualFormIsRefusedTheSameWay() async throws {
        do {
            _ = try await CertificateEnrollmentService().enrollFromManualEntry(
                server: "127.0.0.1", port: 70000,
                truststoreURL: "https://127.0.0.1:\(listener.port)/truststore.p12",
                usercertURL: "https://127.0.0.1:\(listener.port)/user.p12",
                password: "atakatak"
            )
            XCTFail("port 70000 was accepted")
        } catch EnrollmentError.invalidPort(let port) {
            XCTAssertEqual(port, 70000)
        }
        observe(for: 0.3)
        XCTAssertEqual(listener.acceptedCount, 0, "nothing was downloaded")
    }

    func testAGoodPortGoesOnToTheDownload() async throws {
        // The control: a port that is a port is not refused, and the download
        // reaches the server (which closes the connection, so it fails there).
        do {
            _ = try await CertificateEnrollmentService().enrollFromQRCode(link(port: 65535), password: "atakatak")
            XCTFail("the listener cannot have served a certificate")
        } catch EnrollmentError.invalidPort {
            XCTFail("port 65535 is a port")
        } catch {
            // The download failed, as it must.
        }
        waitUntil("the download to reach the server") { listener.acceptedCount >= 1 }
    }
}

// MARK: - Data package

@MainActor
final class DataPackagePortRangeTests: XCTestCase {

    /// A package with one JSON server config whose port is `port`.
    private func package(port: Int) throws -> URL {
        let json = #"{"name":"Port test","host":"203.0.113.9","port":\#(port),"protocol":"tcp"}"#
        let zip = LassoZipWriter.write(entries: [(name: "server.json", data: Data(json.utf8))])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("port-range-\(UUID().uuidString).zip")
        try zip.write(to: url)
        return url
    }

    func testAServerConfigWhosePortIsNotAPortIsSkippedNotTrapped() async throws {
        let savedBefore = ServerManager.shared.servers

        for bad in [70000, 65536, 0, -1] {
            let url = try package(port: bad)
            defer { try? FileManager.default.removeItem(at: url) }

            let manager = DataPackageImportManager()
            try await manager.importPackage(from: url) { _ in }

            XCTAssertEqual(manager.recentImports.first?.itemsImported, 0, "port \(bad): the config was not imported")
        }
        XCTAssertEqual(ServerManager.shared.servers, savedBefore, "no server record was saved")
    }
}

// MARK: - UAS vehicle link

/// The UAS Connect form's port field reaches `MAVLinkConnection.connect`, which
/// turned the number into a UInt16 with UInt16(_:) and trapped on 70000 or -1.
final class MAVLinkPortRangeTests: XCTestCase {

    func testAVehiclePortThatIsNotAPortFailsTheLinkInsteadOfTrapping() {
        for bad in [70000, 65536, 0, -1] {
            let link = MAVLinkConnection()
            var reported: NWConnection.State?
            link.onStateChange = { reported = $0 }

            link.connect(host: "127.0.0.1", port: bad)

            guard case .failed(let error)? = reported, case .posix(let code) = error else {
                return XCTFail("port \(bad): expected the link to fail with EINVAL, got \(String(describing: reported))")
            }
            XCTAssertEqual(code, .EINVAL, "port \(bad)")
            link.disconnect()
        }
    }
}
