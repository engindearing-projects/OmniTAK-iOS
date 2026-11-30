//
//  EmergencyNotificationTests.swift
//  OmniTAKMobileTests
//
//  One alert, one notification. Another operator's 911 is repeated by a TAK Server every few
//  seconds until it is cancelled, and every copy reaches CoTEventHandler. Each copy used to post
//  a notification of its own, with a new identifier each time: one alert left ten "EMERGENCY
//  ALERT" notifications stacked on the phone. Now the first copy of an alert shows one, named
//  after the alert's uid; the later copies update the entry in place; a cancel takes the
//  notification away; and the operator's own alert, coming back from the server, shows none.
//
//  The alerts are shaped the way ATAK sends them: the uid is the sender's own uid plus "-9-1-1",
//  a <link> points back at the sender, and the contact is "<callsign>-Alert".
//

import XCTest
@testable import OmniTAK

// MARK: - An alert, as ATAK sends it

private enum ATAKAlert {
    static let sender = "ANDROID-abc"
    static let uid = "ANDROID-abc-9-1-1"

    static func alert(
        uid: String = uid,
        link: String? = sender,
        callsign: String = "BRAVO-2",
        type: String = "b-a-o-tbl",
        description: String = "911 Alert",
        remarks: String? = nil
    ) -> String {
        var detail = ""
        if let link = link { detail += "<link uid=\"\(link)\" type=\"a-f-G-U-C\" relation=\"p-p\"/>" }
        detail += "<contact callsign=\"\(callsign)-Alert\"/>"
        detail += "<emergency type=\"\(description)\">\(callsign)</emergency>"
        if let remarks = remarks { detail += "<remarks>\(remarks)</remarks>" }
        return event(uid: uid, type: type, detail: detail)
    }

    static func cancel(uid: String = uid, callsign: String = "BRAVO-2") -> String {
        event(uid: uid, type: "b-a-o-can", detail: "<emergency cancel=\"true\">\(callsign)</emergency>")
    }

    private static func event(uid: String, type: String, detail: String) -> String {
        "<event version=\"2.0\" uid=\"\(uid)\" type=\"\(type)\" how=\"h-g-i-g-o\" "
            + "time=\"2026-11-30T18:00:00.000Z\" start=\"2026-11-30T18:00:00.000Z\" stale=\"2026-11-30T18:02:00.000Z\">"
            + "<point lat=\"47.6\" lon=\"-117.4\" hae=\"0\" ce=\"10\" le=\"10\"/>"
            + "<detail>\(detail)</detail></event>"
    }
}

// MARK: - What the handler shows

final class EmergencyNotificationTests: XCTestCase {

    private var center: RecordingNotificationCenter!
    private var handler: CoTEventHandler!
    private var handled = 0
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private let alertID = CoTEventHandler.emergencyNotificationID(uid: ATAKAlert.uid)

    override func setUp() {
        super.setUp()
        center = RecordingNotificationCenter()
        center.status = .authorized            // asked and answered before: nothing to ask here
        handler = CoTEventHandler(notifications: center)
        handler.clock = { [unowned self] in self.now }
        handled = 0
    }

    override func tearDown() {
        handler = nil
        center = nil
        super.tearDown()
    }

    /// Hands the handler one copy of an event, the way the connection does, and waits until it has
    /// dealt with it.
    private func receive(_ xml: String, after seconds: TimeInterval = 0, file: StaticString = #filePath, line: UInt = #line) {
        now = now.addingTimeInterval(seconds)
        guard let event = CoTMessageParser.parse(xml: xml) else {
            return XCTFail("not an event the parser reads: \(xml)", file: file, line: line)
        }
        handled += 1
        handler.handle(event: event)
        waitUntil("the event to be handled", file: file, line: line) { handler.receivedEventCount >= handled }
    }

    // MARK: - One notification per alert

    func testTenCopiesOfOneAlertShowOneNotification() throws {
        for _ in 0..<10 { receive(ATAKAlert.alert()) }

        XCTAssertEqual(center.added.count, 1)
        let request = try XCTUnwrap(center.added.first)
        XCTAssertEqual(request.identifier, "emergency-ANDROID-abc-9-1-1", "named after the alert, not a new one each time")
        XCTAssertEqual(request.content.title, "EMERGENCY ALERT")
        XCTAssertEqual(handler.activeEmergencies.count, 1, "the copies update one entry in place")
    }

    /// Time Sensitive gets the alert through a Focus. It is not marked critical: iOS ignores that
    /// without Apple's Critical Alerts entitlement, which the app does not have.
    func testTheNotificationIsTimeSensitive() throws {
        receive(ATAKAlert.alert())

        let content = try XCTUnwrap(center.added.first).content
        XCTAssertEqual(content.interruptionLevel, .timeSensitive)
        XCTAssertEqual(content.sound, .default)
    }

    /// The entitlement Time Sensitive needs is in the app, so the level is not quietly ignored.
    func testTheAppCarriesTheTimeSensitiveEntitlement() throws {
        let url = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "OmniTAKMobile", withExtension: "entitlements")
                ?? Self.sourceEntitlementsURL(),
            "OmniTAKMobile.entitlements not found"
        )
        let plist = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: Any])
        XCTAssertEqual(plist["com.apple.developer.usernotifications.time-sensitive"] as? Bool, true)
    }

    /// The entitlements file in the source tree, found from this test file's own path.
    private static func sourceEntitlementsURL(file: StaticString = #filePath) -> URL? {
        let url = URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()          // OmniTAKMobileTests
            .deletingLastPathComponent()          // repo root
            .appendingPathComponent("OmniTAKMobile/OmniTAKMobile.entitlements")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func testTheLaterCopiesStillReachTheSubscribers() {
        var published = 0
        let subscription = handler.emergencyAlertPublisher.sink { _ in published += 1 }

        for _ in 0..<10 { receive(ATAKAlert.alert()) }

        XCTAssertEqual(published, 10, "only the notification is once per alert")
        subscription.cancel()
    }

    func testACopyThatCarriesNewTextUpdatesTheEntryAndShowsNothingMore() throws {
        receive(ATAKAlert.alert(remarks: "Down at the gate"))
        receive(ATAKAlert.alert(remarks: "Down at the gate, two hurt"))

        XCTAssertEqual(center.added.count, 1)
        XCTAssertEqual(handler.activeEmergencies.count, 1)
        XCTAssertEqual(handler.activeEmergencies.first?.message, "Down at the gate, two hurt")
    }

    // MARK: - The cancel

    func testACancelTakesTheNotificationAwayAndEndsTheAlert() {
        for _ in 0..<3 { receive(ATAKAlert.alert()) }

        receive(ATAKAlert.cancel())

        XCTAssertEqual(center.removed, [alertID])
        XCTAssertTrue(handler.activeEmergencies.isEmpty)
        XCTAssertEqual(center.added.count, 1, "a cancel shows nothing")
    }

    func testTheSameAlertAgainAfterACancelShowsOneMore() throws {
        for _ in 0..<3 { receive(ATAKAlert.alert()) }
        receive(ATAKAlert.cancel())

        for _ in 0..<5 { receive(ATAKAlert.alert()) }

        XCTAssertEqual(center.added.count, 2, "one for each time the alert was raised")
        XCTAssertEqual(center.added.map { $0.identifier }, [alertID, alertID])
        XCTAssertEqual(handler.activeEmergencies.count, 1)
    }

    func testACancelThatCameBeforeAnyAlertDoesNotSilenceTheNextOne() {
        receive(ATAKAlert.cancel())

        receive(ATAKAlert.alert())

        XCTAssertEqual(center.added.count, 1)
    }

    // MARK: - Whose alert it is

    func testTheOperatorsOwnAlertComingBackFromTheServerShowsNothing() {
        let own = PositionBroadcastService.shared.userUID
        let uid = EmergencyAlert.emergencyUID(forOperator: own)

        for _ in 0..<5 { receive(ATAKAlert.alert(uid: uid, link: own, callsign: "ALPHA-1")) }

        XCTAssertTrue(center.added.isEmpty)
        XCTAssertEqual(handler.activeEmergencies.count, 1, "it is still tracked")
    }

    func testAnAlertThatLinksToTheOperatorsOwnPositionReportShowsNothing() {
        let own = PositionBroadcastService.shared.userUID

        // Not named the way ATAK names it, but linked to the operator's own report.
        receive(ATAKAlert.alert(uid: "SOME-OTHER-UID", link: own))

        XCTAssertTrue(center.added.isEmpty)
    }

    func testAnotherOperatorsAlertThatLinksElsewhereStillShows() {
        let own = PositionBroadcastService.shared.userUID
        XCTAssertNotEqual(ATAKAlert.sender, own)

        receive(ATAKAlert.alert())

        XCTAssertEqual(center.added.count, 1)
    }

    func testTwoOperatorsAlertsShowTwoNotifications() {
        for _ in 0..<5 {
            receive(ATAKAlert.alert())
            receive(ATAKAlert.alert(uid: "ANDROID-def-9-1-1", link: "ANDROID-def", callsign: "CHARLIE-3"))
        }

        XCTAssertEqual(center.added.count, 2)
        XCTAssertEqual(Set(center.added.map { $0.identifier }),
                       ["emergency-ANDROID-abc-9-1-1", "emergency-ANDROID-def-9-1-1"])
        XCTAssertEqual(handler.activeEmergencies.count, 2)
    }

    func testOneOperatorsCancelLeavesTheOthersNotificationAlone() {
        receive(ATAKAlert.alert())
        receive(ATAKAlert.alert(uid: "ANDROID-def-9-1-1", link: "ANDROID-def", callsign: "CHARLIE-3"))

        receive(ATAKAlert.cancel())

        XCTAssertEqual(center.removed, ["emergency-ANDROID-abc-9-1-1"])
        XCTAssertEqual(handler.activeEmergencies.map { $0.uid }, ["ANDROID-def-9-1-1"])
    }

    // MARK: - What it says

    func testTheNotificationNamesTheCallsignWithoutTheAlertSuffix() throws {
        receive(ATAKAlert.alert())

        let body = try XCTUnwrap(center.added.first).content.body
        XCTAssertEqual(body, "BRAVO-2: 911")
        XCTAssertFalse(body.contains("-Alert"))
    }

    func testTheNotificationCarriesTheMessageAndTheKindOfAlert() throws {
        receive(ATAKAlert.alert(type: "b-a-o-pan", description: "Ring The Bell", remarks: "Come to the gate"))

        XCTAssertEqual(try XCTUnwrap(center.added.first).content.body, "BRAVO-2: Ring the Bell - Come to the gate")
    }

    // MARK: - A gap in the copies

    func testCopiesAtThePhonesOwnRateNeverShowASecondNotification() {
        // A phone says an alert again every 30 s. Ten minutes of that is still one alert.
        receive(ATAKAlert.alert())
        for _ in 0..<20 { receive(ATAKAlert.alert(), after: 30) }

        XCTAssertEqual(center.added.count, 1)
    }

    func testACopyAfterALongSilenceIsANewAlertBecauseItsCancelWasMissed() {
        receive(ATAKAlert.alert())
        receive(ATAKAlert.alert(), after: 60)
        XCTAssertEqual(center.added.count, 1)

        // Nothing for longer than the limit: the phone was offline, the alert ended, and the
        // cancel never arrived. The same operator raising another must not be silenced.
        receive(ATAKAlert.alert(), after: CoTEventHandler.emergencySilenceLimit + 1)

        XCTAssertEqual(center.added.count, 2)
        XCTAssertEqual(center.added.map { $0.identifier }, [alertID, alertID])
    }

    func testTheSilenceIsMeasuredFromTheLatestCopyNotTheFirst() {
        receive(ATAKAlert.alert())
        for _ in 0..<4 { receive(ATAKAlert.alert(), after: CoTEventHandler.emergencySilenceLimit - 10) }

        XCTAssertEqual(center.added.count, 1, "copies kept coming, each within the limit of the one before")
    }

    // MARK: - The switch

    func testWithEmergencyAlertsSwitchedOffNothingIsShown() {
        handler.enableEmergencyAlerts = false

        receive(ATAKAlert.alert())

        XCTAssertTrue(center.added.isEmpty)
        XCTAssertEqual(handler.activeEmergencies.count, 1, "the alert is still tracked")
    }
}

// MARK: - What the parser reads out of an alert

final class EmergencyAlertParsingTests: XCTestCase {

    private func parse(_ xml: String, file: StaticString = #filePath, line: UInt = #line) throws -> EmergencyAlert {
        try XCTUnwrap(CoTMessageParser.parseEmergencyAlert(xml: xml), "not read as an alert: \(xml)", file: file, line: line)
    }

    func testAnATAKAlertIsRead() throws {
        let alert = try parse(ATAKAlert.alert(remarks: "Down at the gate"))

        XCTAssertEqual(alert.uid, "ANDROID-abc-9-1-1")
        XCTAssertEqual(alert.alertType, .emergency)
        XCTAssertEqual(alert.callsign, "BRAVO-2", "the contact is BRAVO-2-Alert; the callsign is BRAVO-2")
        XCTAssertEqual(alert.linkedUIDs, ["ANDROID-abc"])
        XCTAssertFalse(alert.cancel)
        XCTAssertEqual(alert.message, "Down at the gate")
        XCTAssertEqual(alert.coordinate.latitude, 47.6, accuracy: 0.0001)
        XCTAssertEqual(alert.coordinate.longitude, -117.4, accuracy: 0.0001)
    }

    func testTheCancelIsRead() throws {
        let cancel = try parse(ATAKAlert.cancel())

        XCTAssertTrue(cancel.cancel)
        XCTAssertEqual(cancel.uid, "ANDROID-abc-9-1-1")
        XCTAssertTrue(cancel.linkedUIDs.isEmpty)
    }

    func testTheOtherKindsOfAlertAreRead() throws {
        XCTAssertEqual(try parse(ATAKAlert.alert(type: "b-a-o-pan", description: "Ring The Bell")).alertType, .ringTheBell)
        XCTAssertEqual(try parse(ATAKAlert.alert(type: "b-a-o-opn", description: "In Contact")).alertType, .inContact)
    }

    func testAnAlertWithNoSuffixKeepsItsCallsign() throws {
        // How an older OmniTAK build named the contact: the callsign itself.
        let xml = ATAKAlert.alert(callsign: "ALPHA-1").replacingOccurrences(of: "ALPHA-1-Alert", with: "ALPHA-1")

        XCTAssertEqual(try parse(xml).callsign, "ALPHA-1")
    }

    func testOnlyATrailingAlertSuffixIsTakenOffTheCallsign() {
        XCTAssertEqual(EmergencyAlert.callsign(fromAlertContact: "BRAVO-2-Alert"), "BRAVO-2")
        XCTAssertEqual(EmergencyAlert.callsign(fromAlertContact: "BRAVO-2"), "BRAVO-2")
        XCTAssertEqual(EmergencyAlert.callsign(fromAlertContact: "ALERT-1-Alert"), "ALERT-1")
        XCTAssertEqual(EmergencyAlert.callsign(fromAlertContact: "X-Alert-2"), "X-Alert-2")
        XCTAssertEqual(EmergencyAlert.callsign(fromAlertContact: "-Alert"), "-Alert", "nothing would be left")
        XCTAssertEqual(EmergencyAlert.callsign(fromAlertContact: "A-Alert-Alert"), "A-Alert")
    }

    func testTheContactDecidesTheCallsignNotACallsignInALink() throws {
        // ATAK's link carries parent_callsign: that is the sender again, but not what the contact says.
        let xml = ATAKAlert.alert(link: nil).replacingOccurrences(
            of: "<contact",
            with: "<link uid=\"ANDROID-abc\" type=\"a-f-G-U-C\" parent_callsign=\"WRONG\" relation=\"p-p\"/><contact")

        let alert = try parse(xml)

        XCTAssertEqual(alert.callsign, "BRAVO-2")
        XCTAssertEqual(alert.linkedUIDs, ["ANDROID-abc"])
    }

    func testEveryLinkIsRead() throws {
        let xml = ATAKAlert.alert().replacingOccurrences(
            of: "<contact",
            with: "<link uid=\"ANDROID-xyz\" type=\"a-f-G-U-C\" relation=\"p-p\"/><contact")

        XCTAssertEqual(try parse(xml).linkedUIDs, ["ANDROID-abc", "ANDROID-xyz"])
    }

    func testTheEmergencyUidIsTheOperatorsUidAndNineOneOne() {
        XCTAssertEqual(EmergencyAlert.emergencyUID(forOperator: "IOS-1234"), "IOS-1234-9-1-1")
    }

    func testAnAlertIsTheOperatorsOwnByItsUidOrByItsLink() throws {
        let own = "IOS-1234"

        XCTAssertTrue(try parse(ATAKAlert.alert(uid: "IOS-1234-9-1-1", link: "IOS-1234")).isFromOperator(own))
        XCTAssertTrue(try parse(ATAKAlert.alert(uid: "IOS-1234-9-1-1", link: nil)).isFromOperator(own), "by its uid")
        XCTAssertTrue(try parse(ATAKAlert.alert(uid: "OTHER", link: "IOS-1234")).isFromOperator(own), "by its link")
        XCTAssertTrue(try parse(ATAKAlert.cancel(uid: "IOS-1234-9-1-1")).isFromOperator(own))
        XCTAssertFalse(try parse(ATAKAlert.alert()).isFromOperator(own))
        XCTAssertFalse(try parse(ATAKAlert.alert(uid: "IOS-12345-9-1-1", link: "IOS-12345")).isFromOperator(own),
                       "another operator whose uid only starts the same")
    }
}
