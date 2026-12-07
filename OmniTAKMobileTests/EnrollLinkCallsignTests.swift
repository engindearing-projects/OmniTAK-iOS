//
//  EnrollLinkCallsignTests.swift
//  OmniTAKMobileTests
//
//  The optional &callsign= on the standard enrollment link:
//    tak://com.atakmap.app/enroll?host=&username=&token=&callsign=ALPHA-1
//  After an enrollment that succeeds, the operator's own callsign becomes it. A link without the
//  parameter behaves as before, and an enrollment that fails leaves the callsign alone.
//
//  Android reads the same parameter with Uri.getQueryParameter, which decodes "+" as a space, so
//  the link is read the same way here: one QR gives one callsign on both platforms.
//
//  The enrollment itself is answered through DeepLinkHandler.enrollWithCSR, so nothing here needs
//  a network. Each test gets its own handler (never DeepLinkHandler.shared, which the app's
//  overlay is watching) and puts the operator's callsign back when it is done.
//

import XCTest
@testable import OmniTAK

final class EnrollLinkCallsignTests: XCTestCase {

    private let callsignKey = "userCallsign"
    private var savedCallsign: String!
    private var savedStoredCallsign: Any?
    private var handler: DeepLinkHandler!
    private let enrolledServer = TAKServer(name: "Test Server", host: "tak.example.com", port: 8089, protocolType: "ssl", useTLS: true)

    override func setUp() {
        super.setUp()
        // The operator's callsign is app-wide and saved to UserDefaults: remember what is there,
        // saved or not, and start every test from a known one.
        savedCallsign = PositionBroadcastService.shared.userCallsign
        savedStoredCallsign = UserDefaults.standard.object(forKey: callsignKey)
        PositionBroadcastService.shared.userCallsign = "BEFORE-1"
        handler = DeepLinkHandler()
    }

    override func tearDown() {
        handler = nil
        PositionBroadcastService.shared.userCallsign = savedCallsign
        if let stored = savedStoredCallsign {
            UserDefaults.standard.set(stored, forKey: callsignKey)
        } else {
            UserDefaults.standard.removeObject(forKey: callsignKey)
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func enrollmentURL(_ extra: String = "") throws -> URL {
        try XCTUnwrap(URL(string: "tak://com.atakmap.app/enroll?host=tak.example.com&username=alpha&token=one-time\(extra)"))
    }

    private func parsedLink(_ extra: String = "") throws -> EnrollmentDeepLink {
        try XCTUnwrap(EnrollmentDeepLink.parse(url: enrollmentURL(extra)))
    }

    private func clean(_ raw: String?) -> String? {
        EnrollmentDeepLink.sanitizeCallsign(raw)
    }

    /// Opens `url` the way both entry points do (the OS and the in-app scanner end in handleURL) and
    /// waits until the enrollment has finished, one way or the other.
    private func open(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        handler.showEnrollmentSuccess = false
        handler.lastError = nil
        handler.handleURL(url)
        waitUntil("the enrollment to finish", file: file, line: line) {
            handler.showEnrollmentSuccess || handler.lastError != nil
        }
    }

    private var operatorCallsign: String { PositionBroadcastService.shared.userCallsign }
    private var storedCallsign: String? { UserDefaults.standard.string(forKey: callsignKey) }

    // MARK: - sanitizeCallsign

    func testAnOrdinaryCallsignIsKept() {
        XCTAssertEqual(clean("ALPHA-1"), "ALPHA-1")
        XCTAssertEqual(clean("ALPHA 1"), "ALPHA 1", "a space inside is part of the name")
    }

    func testOuterWhitespaceIsTrimmed() {
        XCTAssertEqual(clean("  ALPHA-1  "), "ALPHA-1")
        XCTAssertEqual(clean("\u{00A0}ALPHA-1\u{2003}"), "ALPHA-1", "no-break and wide spaces are whitespace too")
    }

    func testNoCallsignAndABlankOneAreNil() {
        XCTAssertNil(clean(nil))
        XCTAssertNil(clean(""))
        XCTAssertNil(clean("   "))
        XCTAssertNil(clean("\u{0}\u{1F}\u{7F}\u{9F}"), "nothing but control characters is nothing")
        XCTAssertNil(clean(" \u{0} \u{85} "))
    }

    func testControlCharactersAreDropped() {
        XCTAssertEqual(clean("AL\u{0}PH\u{1F}A\u{7F}-\u{80}\u{9F}1"), "ALPHA-1")
        XCTAssertEqual(clean("ALPHA\r\n-1"), "ALPHA-1", "a line break is dropped, not turned into a space")
        XCTAssertEqual(clean("\tALPHA-1\t"), "ALPHA-1")
    }

    func testTheControlRangesEndWhereKotlinsIsISOControlEnds() {
        // U+001F and U+007F and U+009F are control; U+0020, U+007E and U+00A0 are not.
        XCTAssertEqual(clean("A\u{1F}B"), "AB")
        XCTAssertEqual(clean("A\u{20}B"), "A B")
        XCTAssertEqual(clean("A~B"), "A~B")
        XCTAssertEqual(clean("A\u{7F}B"), "AB")
        XCTAssertEqual(clean("A\u{9F}B"), "AB")
        XCTAssertEqual(clean("A\u{A0}B"), "A\u{A0}B", "U+00A0 is just past the control range")
    }

    func testAtMostFortyCharactersAreKept() {
        XCTAssertEqual(EnrollmentDeepLink.maxCallsignLength, 40)
        XCTAssertEqual(clean(String(repeating: "A", count: 39)), String(repeating: "A", count: 39))
        XCTAssertEqual(clean(String(repeating: "A", count: 40)), String(repeating: "A", count: 40))
        XCTAssertEqual(clean(String(repeating: "A", count: 41)), String(repeating: "A", count: 40))
        XCTAssertEqual(clean(String(repeating: "A", count: 300)), String(repeating: "A", count: 40))
    }

    func testTheCapCountsCharactersAndNeverCutsOneInHalf() {
        let thumbs = String(repeating: "\u{1F44D}\u{1F3FD}", count: 50)   // 50 characters of 2 scalars each
        XCTAssertEqual(clean(thumbs), String(repeating: "\u{1F44D}\u{1F3FD}", count: 40))
        XCTAssertEqual(clean(String(repeating: "\u{00E9}", count: 50)), String(repeating: "\u{00E9}", count: 40))
    }

    func testTheCutIsTrimmedAgain() {
        // 39 letters, a space, then more: the cap lands on the space and nothing is left dangling.
        let raw = String(repeating: "A", count: 39) + " " + "TAIL"
        XCTAssertEqual(clean(raw), String(repeating: "A", count: 39))
    }

    func testWhitespaceAndControlCharactersDoNotUseUpTheCap() {
        let padded = String(repeating: " ", count: 10) + String(repeating: "A", count: 40)
        XCTAssertEqual(clean(padded), String(repeating: "A", count: 40), "trimmed before it is cut")
        let hidden = String(repeating: "\u{1}", count: 50) + "ALPHA-1"
        XCTAssertEqual(clean(hidden), "ALPHA-1", "dropped before it is cut")
    }

    // MARK: - The link

    func testALinkCarriesItsCallsign() throws {
        XCTAssertEqual(try parsedLink("&callsign=ALPHA-1").callsign, "ALPHA-1")
    }

    func testALinkWithoutOneHasNone() throws {
        XCTAssertNil(try parsedLink().callsign)
    }

    func testABlankCallsignInALinkIsNone() throws {
        for extra in ["&callsign=", "&callsign", "&callsign=%20%20", "&callsign=+++", "&callsign=%00%1F"] {
            XCTAssertNil(try parsedLink(extra).callsign, extra)
        }
    }

    func testTheCallsignIsCleanedAsTheLinkIsRead() throws {
        XCTAssertEqual(try parsedLink("&callsign=%20ALPHA-1%0D%0A").callsign, "ALPHA-1")
        XCTAssertEqual(try parsedLink("&callsign=" + String(repeating: "B", count: 60)).callsign, String(repeating: "B", count: 40))
    }

    func testAPlusInTheCallsignIsASpaceAsOnAndroid() throws {
        XCTAssertEqual(try parsedLink("&callsign=ALPHA+1").callsign, "ALPHA 1")
    }

    func testPercentTwentyInTheCallsignIsASpace() throws {
        XCTAssertEqual(try parsedLink("&callsign=ALPHA%201").callsign, "ALPHA 1")
    }

    func testPercentTwoBInTheCallsignIsAPlus() throws {
        XCTAssertEqual(try parsedLink("&callsign=ALPHA%2B1").callsign, "ALPHA+1")
    }

    func testPercentEscapesOfNonASCIIAreDecodedAsUTF8() throws {
        XCTAssertEqual(try parsedLink("&callsign=%C3%89CHO-1").callsign, "\u{00C9}CHO-1")
    }

    func testACallsignThatCannotBeDecodedIsNoneAndTheLinkStillParses() throws {
        // %FF is not UTF-8. Android keeps such a value with replacement characters in it; here
        // there is no callsign, and the enrollment goes ahead without one.
        let link = try parsedLink("&callsign=%FF")
        XCTAssertNil(link.callsign)
        XCTAssertEqual(link.host, "tak.example.com")
    }

    func testTheFirstCallsignInALinkIsTheOneUsed() throws {
        XCTAssertEqual(try parsedLink("&callsign=ALPHA-1&callsign=BRAVO-2").callsign, "ALPHA-1")
    }

    func testTheOtherParametersAreReadAsBefore() throws {
        // "+" in the token is still a "+": only the callsign is read the way Android reads it.
        let url = try XCTUnwrap(URL(string:
            "tak://com.atakmap.app/enroll?host=tak.example.com%3A8089&username=al+pha&token=a+b%2Bc&apiport=9443&enrollmentport=8446&callsign=ALPHA+1"))
        let link = try XCTUnwrap(EnrollmentDeepLink.parse(url: url))
        XCTAssertEqual(link.host, "tak.example.com")
        XCTAssertEqual(link.port, 8089)
        XCTAssertEqual(link.username, "al+pha")
        XCTAssertEqual(link.token, "a+b+c")
        XCTAssertEqual(link.apiPort, 9443)
        XCTAssertEqual(link.enrollmentPort, 8446)
        XCTAssertEqual(link.callsign, "ALPHA 1")
    }

    func testTheLinkParserHandsTheCallsignOn() throws {
        guard case .enrollment(let link)? = TAKDeepLink.parse(url: try enrollmentURL("&callsign=ALPHA-1")) else {
            return XCTFail("an /enroll link with a token is an enrollment link")
        }
        XCTAssertEqual(link.callsign, "ALPHA-1")
    }

    // MARK: - The enrollment

    func testTheEnrollmentIsAskedForWhatTheLinkSaysAndNothingMore() throws {
        var asked: CSREnrollmentConfiguration?
        handler.enrollWithCSR = { [enrolledServer] config in
            asked = config
            return enrolledServer
        }

        open(try enrollmentURL("&port=8090&enrollmentport=8447&apiport=9443&callsign=ALPHA-1"))

        let config = try XCTUnwrap(asked)
        XCTAssertEqual(config.serverHost, "tak.example.com")
        XCTAssertEqual(config.serverPort, 8090)
        XCTAssertEqual(config.enrollmentPort, 8447)
        XCTAssertEqual(config.username, "alpha")
        XCTAssertEqual(config.password, "one-time", "the one-time token is the password")
        XCTAssertEqual(config.secureAPIPort, 9443)
        XCTAssertTrue(config.useSSL)
        XCTAssertTrue(config.trustSelfSignedCerts)
    }

    func testUntilItIsReplacedTheSeamIsTheRealEnrollment() async throws {
        // An empty host is refused by the real service's own check before anything goes on the
        // wire, so this reaches CSREnrollmentService without a network.
        let config = CSREnrollmentConfiguration(
            serverHost: "", serverPort: 8089, enrollmentPort: 8446,
            username: "u", password: "p", useSSL: true, trustSelfSignedCerts: true)
        do {
            _ = try await DeepLinkHandler().enrollWithCSR(config)
            XCTFail("an empty host should have been refused")
        } catch CSREnrollmentError.configurationError {
            // the real service answered
        }
    }

    func testAnEnrollmentThatSucceedsSetsTheOperatorsCallsign() throws {
        handler.enrollWithCSR = { [enrolledServer] _ in enrolledServer }

        open(try enrollmentURL("&callsign=ALPHA-1"))

        XCTAssertNil(handler.lastError)
        XCTAssertTrue(handler.showEnrollmentSuccess)
        XCTAssertEqual(operatorCallsign, "ALPHA-1")
        XCTAssertEqual(storedCallsign, "ALPHA-1", "it is saved, not only shown")
        XCTAssertEqual(handler.enrolledCallsign, "ALPHA-1")
        XCTAssertEqual(handler.enrolledServerName, "Test Server")
        XCTAssertEqual(handler.enrollmentSuccessMessage, "Connected to Test Server as ALPHA-1!")
    }

    func testThePlusFormOfTheCallsignReachesTheOperator() throws {
        handler.enrollWithCSR = { [enrolledServer] _ in enrolledServer }

        open(try enrollmentURL("&callsign=ALPHA+1"))

        XCTAssertEqual(operatorCallsign, "ALPHA 1")
        XCTAssertEqual(handler.enrollmentSuccessMessage, "Connected to Test Server as ALPHA 1!")
    }

    func testTheCallsignIsNotSetUntilTheEnrollmentHasSucceeded() throws {
        var seenWhileEnrolling: String?
        var published: String? = "unset"
        handler.enrollWithCSR = { [enrolledServer, handler] _ in
            seenWhileEnrolling = await MainActor.run { PositionBroadcastService.shared.userCallsign }
            published = await MainActor.run { handler?.enrolledCallsign }
            return enrolledServer
        }

        open(try enrollmentURL("&callsign=ALPHA-1"))

        XCTAssertEqual(seenWhileEnrolling, "BEFORE-1", "still the old callsign while the server is being asked")
        XCTAssertNil(published)
        XCTAssertEqual(operatorCallsign, "ALPHA-1")
    }

    func testAnEnrollmentThatFailsLeavesTheCallsignAlone() throws {
        handler.enrollWithCSR = { _ in throw CSREnrollmentError.authenticationFailed }

        open(try enrollmentURL("&callsign=ALPHA-1"))

        XCTAssertNotNil(handler.lastError)
        XCTAssertFalse(handler.showEnrollmentSuccess)
        XCTAssertEqual(operatorCallsign, "BEFORE-1")
        XCTAssertEqual(storedCallsign, "BEFORE-1")
        XCTAssertNil(handler.enrolledCallsign)
    }

    func testALinkWithoutACallsignBehavesAsBefore() throws {
        handler.enrollWithCSR = { [enrolledServer] _ in enrolledServer }

        open(try enrollmentURL())

        XCTAssertTrue(handler.showEnrollmentSuccess)
        XCTAssertEqual(operatorCallsign, "BEFORE-1", "the operator keeps the callsign they had")
        XCTAssertNil(handler.enrolledCallsign)
        XCTAssertEqual(handler.enrollmentSuccessMessage, "Connected to Test Server!")
    }

    func testALinkWithABlankCallsignLeavesTheOperatorsCallsignAlone() throws {
        handler.enrollWithCSR = { [enrolledServer] _ in enrolledServer }

        open(try enrollmentURL("&callsign=%20"))

        XCTAssertTrue(handler.showEnrollmentSuccess)
        XCTAssertEqual(operatorCallsign, "BEFORE-1")
        XCTAssertEqual(handler.enrollmentSuccessMessage, "Connected to Test Server!")
    }

    func testALinkWithoutACallsignShowsNoNameLeftOverFromTheLinkBefore() throws {
        handler.enrollWithCSR = { [enrolledServer] _ in enrolledServer }
        open(try enrollmentURL("&callsign=ALPHA-1"))
        XCTAssertEqual(handler.enrolledCallsign, "ALPHA-1")

        var enrolling = false
        var publishedWhileEnrolling: String? = "unset"
        handler.enrollWithCSR = { [enrolledServer, handler] _ in
            enrolling = true
            publishedWhileEnrolling = await MainActor.run { handler?.enrolledCallsign }
            return enrolledServer
        }
        open(try enrollmentURL())

        XCTAssertTrue(enrolling)
        XCTAssertNil(publishedWhileEnrolling, "cleared as soon as the next link starts, not only when it ends")
        XCTAssertNil(handler.enrolledCallsign)
        XCTAssertEqual(handler.enrollmentSuccessMessage, "Connected to Test Server!")
        XCTAssertEqual(operatorCallsign, "ALPHA-1", "a link without one does not undo the last one")
    }

    func testALinkThatFailsAfterOneWithACallsignShowsNoName() throws {
        handler.enrollWithCSR = { [enrolledServer] _ in enrolledServer }
        open(try enrollmentURL("&callsign=ALPHA-1"))

        handler.enrollWithCSR = { _ in throw CSREnrollmentError.authenticationFailed }
        open(try enrollmentURL("&callsign=BRAVO-2"))

        XCTAssertNil(handler.enrolledCallsign)
        XCTAssertEqual(operatorCallsign, "ALPHA-1", "the failed link did not set its callsign")
    }

    func testAPasswordEnrollmentLinkNeverTouchesTheCallsign() throws {
        handler.enrollWithCSR = { [enrolledServer] _ in enrolledServer }

        open(try XCTUnwrap(URL(string: "tak://enroll?host=tak.example.com&username=u&password=p&callsign=ALPHA-1")))

        XCTAssertTrue(handler.showEnrollmentSuccess)
        XCTAssertEqual(operatorCallsign, "BEFORE-1")
        XCTAssertNil(handler.enrolledCallsign)
        XCTAssertEqual(handler.enrollmentSuccessMessage, "Connected to Test Server!")
    }

    func testAPasswordLinkAfterALinkWithACallsignShowsNoName() throws {
        handler.enrollWithCSR = { [enrolledServer] _ in enrolledServer }
        open(try enrollmentURL("&callsign=ALPHA-1"))
        XCTAssertEqual(handler.enrolledCallsign, "ALPHA-1")

        open(try XCTUnwrap(URL(string: "tak://enroll?host=tak.example.com&username=u&password=p")))

        XCTAssertNil(handler.enrolledCallsign)
        XCTAssertEqual(handler.enrollmentSuccessMessage, "Connected to Test Server!")
    }

    func testTheOverlayLineBeforeAnythingHasHappened() {
        XCTAssertEqual(handler.enrollmentSuccessMessage, "Connected to server!", "the words the overlay always used")
    }
}
