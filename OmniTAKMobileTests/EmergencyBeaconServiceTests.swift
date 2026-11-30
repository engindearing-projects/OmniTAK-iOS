//
//  EmergencyBeaconServiceTests.swift
//  OmniTAKMobileTests
//
//  The Emergency tool against a loopback TAK server. Nothing in the app calls
//  EmergencyBeaconService.configure, so the service has to reach the server
//  through the app's own TAKService. Before it did, every broadcast ended in
//  "TAKService not configured": the screen said the emergency was active and
//  nothing was sent, not the alert and not its cancellation.
//
//  What it sends has to be what ATAK and TAK Server expect of an alert. A TAK
//  Server stores an alert under its event uid and repeats it to every client
//  until a cancel arrives with the same uid and cancel="true"; ATAK drops an
//  alert that has no <link>. So one operator has one alert, named
//  <own position uid>-9-1-1 in every broadcast and in the cancel.
//
//  An emergency lasts until the operator cancels it, across a restart (ATAK keeps its emergency
//  on in the same way), and so does a cancel that is still owed. An emergency saved by a build
//  that could not send an alert, with no usable format and nothing counted as sent, is a
//  leftover: it is cleared at launch and never becomes a real alert.
//
//  A cancel has three cases. Nothing was ever sent for the emergency: it ends at once and
//  nothing is sent. A server takes the cancel: it ends. No server takes it: the emergency is
//  over on the phone, no alert is sent again, and the cancel is kept and retried until a server
//  takes it, because a server may be repeating the alert until then.
//
//  These tests never call configure, the same as the app.
//

import XCTest
import CoreLocation
@testable import OmniTAK

// MARK: - Reading a CoT event

/// A CoT event read with an XML parser, so a test checks what a receiver would see and not how the
/// text happens to be spelled.
final class EmergencyXML: NSObject, XMLParserDelegate {

    struct Element {
        let name: String
        let attributes: [String: String]
        var text = ""
    }

    /// Every element, in document order.
    private(set) var elements: [Element] = []
    private var open: [Int] = []

    /// nil when `xml` is not well-formed.
    init?(_ xml: String) {
        super.init()
        let parser = XMLParser(data: Data(xml.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        parser.delegate = self
        guard parser.parse() else { return nil }
    }

    func first(_ name: String) -> Element? {
        elements.first { $0.name == name }
    }

    /// The names of the elements inside `<detail>`, in order.
    var detailChildren: [String] {
        guard let start = elements.firstIndex(where: { $0.name == "detail" }) else { return [] }
        return elements[(start + 1)...].map { $0.name }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        elements.append(Element(name: elementName, attributes: attributeDict))
        open.append(elements.count - 1)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let index = open.last { elements[index].text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = open.popLast()
    }
}

// MARK: - The service, against a loopback server

final class EmergencyBeaconServiceTests: XCTestCase {

    private var server: LoopbackTAKServer!
    private var record: TAKServer!
    private let service = TAKService.shared
    private let beacon = EmergencyBeaconService.shared
    private var originalLookup: ((UUID) -> TAKServer?)!
    private var originalEnabled: (() -> [TAKServer])!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // The emergency state is saved across launches. A test host that was left with one active
        // must not start from it. (A cancel would not do: with no server connected a cancel does
        // not end an emergency.)
        beacon.discardEmergency()
        service.disconnect()
        originalLookup = service.serverLookup
        originalEnabled = service.enabledServers

        server = LoopbackTAKServer()
        try server.start()
        let loopback = TAKServer(name: "Loopback", host: "127.0.0.1", port: server.port, protocolType: "tcp", useTLS: false)
        record = loopback
        service.serverLookup = { id in id == loopback.id ? loopback : nil }
        service.enabledServers = { [loopback] }
    }

    override func tearDown() {
        beacon.discardEmergency()
        service.disconnect()
        service.serverLookup = originalLookup
        service.enabledServers = originalEnabled
        server?.stop()
        server = nil
        record = nil
        super.tearDown()
    }

    private var selfUID: String { PositionBroadcastService.shared.userUID }
    private var alertUID: String { selfUID + "-9-1-1" }
    private var callsign: String { PositionBroadcastService.shared.userCallsign }

    private func frames(ofType type: String) -> [LoopbackTAKServer.Frame] {
        server.allFrames.filter { $0.type == type }
    }

    private func connectAndWait() {
        service.connectToServer(record)
        waitUntil("the link to come up") { service.isConnectedTo(serverId: record.id) }
    }

    /// The emergency as it is saved on disk now.
    private var savedState: EmergencyState? {
        UserDefaults.standard.data(forKey: EmergencyBeaconService.userDefaultsKey)
            .flatMap { try? JSONDecoder().decode(EmergencyState.self, from: $0) }
    }

    private func emergencyFrames() -> [LoopbackTAKServer.Frame] {
        server.allFrames.filter { ($0.type ?? "").hasPrefix("b-a-o-") }
    }

    private func event(of frame: LoopbackTAKServer.Frame?, file: StaticString = #filePath, line: UInt = #line) throws -> EmergencyXML {
        let raw = try XCTUnwrap(frame, "no frame", file: file, line: line).raw
        return try XCTUnwrap(EmergencyXML(raw), "not well-formed XML: \(raw)", file: file, line: line)
    }

    // MARK: - Reaching the server

    func testAnAlertReachesTheServerWithoutTheServiceEverBeingConfigured() {
        connectAndWait()

        beacon.activateEmergency(type: .alert911)

        waitUntil("the 911 alert to reach the server") { !frames(ofType: EmergencyType.alert911.cotType).isEmpty }
        let alert = frames(ofType: EmergencyType.alert911.cotType).first
        XCTAssertEqual(alert?.raw.contains("<emergency type=\"911 Alert\">"), true, alert?.raw ?? "no alert frame")
        XCTAssertTrue(beacon.emergencyState.isActive)
        XCTAssertGreaterThanOrEqual(beacon.emergencyState.broadcastCount, 1)
        XCTAssertTrue(beacon.lastBroadcastStatus.hasPrefix("Broadcast #1 sent"), beacon.lastBroadcastStatus)
    }

    func testCancellingTellsTheServer() {
        connectAndWait()
        beacon.activateEmergency(type: .alert911)
        waitUntil("the 911 alert to reach the server") { !frames(ofType: EmergencyType.alert911.cotType).isEmpty }

        beacon.cancelEmergency()

        waitUntil("the cancellation to reach the server") { !frames(ofType: EmergencyType.cancel.cotType).isEmpty }
        XCTAssertFalse(beacon.emergencyState.isActive)
    }

    // MARK: - The alert

    func testTheAlertIsInTheFormATAKAndTAKServerExpect() throws {
        connectAndWait()

        beacon.activateEmergency(type: .alert911, message: "Down and need help")

        waitUntil("the 911 alert to reach the server") { !frames(ofType: "b-a-o-tbl").isEmpty }
        let frame = try XCTUnwrap(frames(ofType: "b-a-o-tbl").first)
        let alert = try event(of: frame)

        XCTAssertEqual(frame.uid, alertUID, "the uid is the operator's own, and -9-1-1")
        let link = try XCTUnwrap(alert.first("link"), "ATAK drops an alert without a link")
        XCTAssertEqual(link.attributes["uid"], selfUID)
        XCTAssertEqual(link.attributes["type"], PositionBroadcastService.selfCoTType)
        XCTAssertEqual(link.attributes["relation"], "p-p")
        XCTAssertEqual(alert.first("contact")?.attributes["callsign"], callsign + "-Alert")
        let emergency = try XCTUnwrap(alert.first("emergency"))
        XCTAssertEqual(emergency.attributes["type"], "911 Alert")
        XCTAssertNil(emergency.attributes["cancel"])
        XCTAssertEqual(emergency.text, callsign)
        XCTAssertTrue(try XCTUnwrap(alert.first("remarks")).text.hasPrefix("Down and need help"))
        XCTAssertEqual(alert.detailChildren, ["link", "contact", "emergency", "remarks"],
                       "no team group, no status, no takv: this is not a position report")
    }

    func testTheLinkNamesTheOperatorsOwnPositionReport() throws {
        // What the app really sends as its own position, and what the alert links back to.
        let report = PositionBroadcastService.shared.generateSelfSACoT(location: CLLocation(latitude: 47.6588, longitude: -117.4260))
        let alert = EmergencyBeaconService.buildCoT(
            type: .alert911, message: "m", callsign: callsign, selfUID: selfUID,
            latitude: 47.6588, longitude: -117.4260, altitude: 0, positionKnown: true)

        let link = try XCTUnwrap(EmergencyXML(alert)?.first("link"))

        XCTAssertEqual(link.attributes["type"], TAKPing.eventType(of: report))
        XCTAssertEqual(link.attributes["uid"], TAKPing.eventUID(of: report))
    }

    func testEveryBroadcastOfOneEmergencyCarriesTheSameUid() {
        connectAndWait()
        beacon.activateEmergency(type: .alert911)
        waitUntil("the first alert") { frames(ofType: "b-a-o-tbl").count >= 1 }

        // The 30 s timer's tick, without the wait.
        beacon.sendEmergencyBroadcast()

        waitUntil("the second alert") { frames(ofType: "b-a-o-tbl").count >= 2 }
        let uids = frames(ofType: "b-a-o-tbl").compactMap { $0.uid }
        XCTAssertEqual(Set(uids), [alertUID], "one operator, one alert: the server updates it in place")
        XCTAssertEqual(beacon.emergencyState.broadcastCount, uids.count)
    }

    func testInContactIsSentAsATAKSendsIt() throws {
        connectAndWait()

        beacon.activateEmergency(type: .inContact)

        waitUntil("the In Contact alert") { !frames(ofType: "b-a-o-opn").isEmpty }
        let alert = try event(of: frames(ofType: "b-a-o-opn").first)
        XCTAssertEqual(alert.first("emergency")?.attributes["type"], "In Contact")
        XCTAssertEqual(frames(ofType: "b-a-o-opn").first?.uid, alertUID)
        XCTAssertTrue(frames(ofType: "a-f-G-U-C-I").isEmpty, "not a friendly infantry unit")
    }

    func testTheGeneralAlertIsSentAsRingTheBell() throws {
        connectAndWait()

        beacon.activateEmergency(type: .alert)

        waitUntil("the general alert") { !frames(ofType: "b-a-o-pan").isEmpty }
        let alert = try event(of: frames(ofType: "b-a-o-pan").first)
        XCTAssertEqual(alert.first("emergency")?.attributes["type"], "Ring The Bell")
        XCTAssertEqual(frames(ofType: "b-a-o-pan").first?.uid, alertUID)
        XCTAssertTrue(frames(ofType: "b-a-o-tbl").isEmpty, "it is no longer a 911 alert")
        XCTAssertEqual(EmergencyType.alert.displayName, "Alert", "the screen still calls it Alert")
    }

    // MARK: - The cancel

    func testTheCancelEndsTheSameAlert() throws {
        connectAndWait()
        beacon.activateEmergency(type: .alert911)
        waitUntil("the 911 alert") { !frames(ofType: "b-a-o-tbl").isEmpty }

        beacon.cancelEmergency()

        waitUntil("the cancel") { !frames(ofType: "b-a-o-can").isEmpty }
        let frame = try XCTUnwrap(frames(ofType: "b-a-o-can").first)
        XCTAssertEqual(frame.uid, alertUID, "the same uid as the alert, which is how the server finds it")
        let cancel = try event(of: frame)
        let emergency = try XCTUnwrap(cancel.first("emergency"))
        XCTAssertEqual(emergency.attributes["cancel"], "true")
        XCTAssertNil(emergency.attributes["type"])
        XCTAssertEqual(emergency.text, callsign)
        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertFalse(beacon.isBroadcasting)
        XCTAssertTrue(beacon.lastBroadcastStatus.hasPrefix("Cancel sent"), beacon.lastBroadcastStatus)
    }

    func testActivatingSavesTheFormatThatSentIt() throws {
        connectAndWait()

        beacon.activateEmergency(type: .alert911)

        XCTAssertEqual(EmergencyState.currentFormat, 2)
        XCTAssertEqual(beacon.emergencyState.format, 2)
        XCTAssertEqual(try XCTUnwrap(savedState).format, 2)
    }

    func testACancelBeforeAnythingWasSentEndsItAtOnceAndSendsNothing() throws {
        // No server is connected, so the alert is never handed to anyone: nothing to cancel anywhere.
        beacon.activateEmergency(type: .alert911)
        XCTAssertEqual(beacon.emergencyState.broadcastCount, 0)

        beacon.cancelEmergency()

        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertNil(beacon.emergencyState.cancelPending, "no cancel is owed: nothing went out")
        XCTAssertFalse(beacon.isBroadcasting)
        XCTAssertFalse(beacon.isRetryingCancel)
        XCTAssertEqual(beacon.lastBroadcastStatus, EmergencyBeaconService.neverSentStatus)
        XCTAssertEqual(savedState, .inactive)

        // And a link coming up later has nothing to send.
        connectAndWait()
        observe(for: 1)
        XCTAssertTrue(emergencyFrames().isEmpty, "no alert and no cancel")
    }

    func testACancelAServerTakesEndsTheEmergency() throws {
        connectAndWait()
        beacon.activateEmergency(type: .alert911)
        waitUntil("the 911 alert") { !frames(ofType: "b-a-o-tbl").isEmpty }

        beacon.cancelEmergency()

        waitUntil("the cancel") { !frames(ofType: "b-a-o-can").isEmpty }
        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertNil(beacon.emergencyState.cancelPending)
        XCTAssertFalse(beacon.isBroadcasting)
        XCTAssertFalse(beacon.isRetryingCancel)
        XCTAssertTrue(beacon.lastBroadcastStatus.hasPrefix("Cancel sent at"), beacon.lastBroadcastStatus)
        XCTAssertEqual(savedState, .inactive)
    }

    func testACancelNoServerTookIsKeptAndGoesOutWhenALinkComesUp() throws {
        connectAndWait()
        beacon.activateEmergency(type: .alert911)
        waitUntil("the 911 alert") { !frames(ofType: "b-a-o-tbl").isEmpty }
        let alertsSent = frames(ofType: "b-a-o-tbl").count
        service.disconnect()
        waitUntil("the link to go down") { !service.isConnectedTo(serverId: record.id) }

        beacon.cancelEmergency()

        // The emergency is over on the phone, and the cancel is owed.
        XCTAssertFalse(beacon.emergencyState.isActive, "the operator can raise a new alert")
        XCTAssertEqual(beacon.emergencyState.cancelPending, true)
        XCTAssertFalse(beacon.isBroadcasting, "no alert is sent again")
        XCTAssertTrue(beacon.isRetryingCancel)
        XCTAssertEqual(beacon.lastBroadcastStatus, "Cancelled. The cancel will be sent when a server connection is back.")
        XCTAssertEqual(beacon.lastBroadcastStatus, EmergencyBeaconService.cancelPendingStatus)
        XCTAssertEqual(try XCTUnwrap(savedState).cancelPending, true, "saved, so a restart does not forget it")
        XCTAssertFalse(try XCTUnwrap(savedState).isActive)

        // Neither the 30 s tick nor a retry with no link sends an alert, or ends the wait.
        XCTAssertFalse(beacon.sendEmergencyBroadcast())
        XCTAssertFalse(beacon.retryPendingCancel())
        XCTAssertEqual(beacon.emergencyState.cancelPending, true)

        // A link comes up: the cancel goes out, with the uid of the alert.
        connectAndWait()
        waitUntil("the cancel to reach the server") { !frames(ofType: "b-a-o-can").isEmpty }
        let frame = try XCTUnwrap(frames(ofType: "b-a-o-can").first)
        XCTAssertEqual(frame.uid, alertUID)
        XCTAssertEqual(try event(of: frame).first("emergency")?.attributes["cancel"], "true")
        XCTAssertEqual(frames(ofType: "b-a-o-tbl").count, alertsSent, "no alert went out between the cancel and the cancel")
        XCTAssertNil(beacon.emergencyState.cancelPending)
        XCTAssertFalse(beacon.isRetryingCancel)
        XCTAssertTrue(beacon.lastBroadcastStatus.hasPrefix("Cancel sent at"), beacon.lastBroadcastStatus)
        XCTAssertEqual(savedState, .inactive)
    }

    func testNoAlertFollowsACancel() throws {
        connectAndWait()
        beacon.activateEmergency(type: .alert911)
        waitUntil("the 911 alert") { !frames(ofType: "b-a-o-tbl").isEmpty }
        beacon.cancelEmergency()
        waitUntil("the cancel") { !frames(ofType: "b-a-o-can").isEmpty }
        let alertsSent = frames(ofType: "b-a-o-tbl").count

        XCTAssertFalse(beacon.sendEmergencyBroadcast(), "the tick of a cancelled emergency sends nothing")

        observe(for: 1)
        XCTAssertEqual(frames(ofType: "b-a-o-tbl").count, alertsSent)
    }

    func testANewEmergencyWhileACancelIsPendingClearsIt() throws {
        connectAndWait()
        beacon.activateEmergency(type: .alert911)
        waitUntil("the 911 alert") { !frames(ofType: "b-a-o-tbl").isEmpty }
        service.disconnect()
        waitUntil("the link to go down") { !service.isConnectedTo(serverId: record.id) }
        beacon.cancelEmergency()
        XCTAssertEqual(beacon.emergencyState.cancelPending, true)

        beacon.activateEmergency(type: .inContact)

        XCTAssertTrue(beacon.emergencyState.isActive)
        XCTAssertNil(beacon.emergencyState.cancelPending, "the pending cancel is dropped")
        XCTAssertFalse(beacon.isRetryingCancel)
        XCTAssertTrue(beacon.isBroadcasting)
        XCTAssertNil(try XCTUnwrap(savedState).cancelPending)

        // The link comes back: what goes out is the new alert, under the same uid, and no cancel.
        connectAndWait()
        beacon.sendEmergencyBroadcast()
        waitUntil("the new alert") { !frames(ofType: "b-a-o-opn").isEmpty }
        observe(for: 1)
        XCTAssertEqual(frames(ofType: "b-a-o-opn").first?.uid, alertUID)
        XCTAssertTrue(frames(ofType: "b-a-o-can").isEmpty, "the old cancel must not end the new alert")
    }

    // MARK: - An emergency that was left on

    /// An emergency as the app left it when it last ran: on, and sent `count` times.
    private func savedEmergency(format: Int?, count: Int = 4) -> EmergencyState {
        EmergencyState(
            isActive: true, type: EmergencyType.alert911.rawValue, message: "Down and need help",
            activatedAt: Date(timeIntervalSinceNow: -600), lastBroadcast: Date(timeIntervalSinceNow: -30),
            broadcastCount: count, format: format)
    }

    func testARestoredEmergencyIsSentAtOnceWhenAServerIsAlreadyConnected() throws {
        connectAndWait()
        waitUntil("the app to publish the link") { service.isConnected }

        // The way init picks up an emergency saved by the last run. activateEmergency is never called.
        beacon.restore(savedEmergency(format: 2))

        XCTAssertEqual(beacon.emergencyState.broadcastCount, 5, "sent before restore returned: no wait for the 30 s timer")
        waitUntil("the restored alert to reach the server") { !frames(ofType: "b-a-o-tbl").isEmpty }
        let frame = try XCTUnwrap(frames(ofType: "b-a-o-tbl").first)
        XCTAssertEqual(frame.uid, alertUID)
        let alert = try event(of: frame)
        XCTAssertEqual(alert.first("emergency")?.attributes["type"], "911 Alert")
        XCTAssertTrue(try XCTUnwrap(alert.first("remarks")).text.hasPrefix("Down and need help"))
        XCTAssertTrue(beacon.emergencyState.isActive)
        XCTAssertTrue(beacon.isBroadcasting, "and it goes on every 30 s")
        XCTAssertEqual(try XCTUnwrap(savedState).isActive, true)
    }

    func testARestoredEmergencyIsSentAsSoonAsALinkComesUp() throws {
        // As at a launch: the emergency is picked up before any server is connected.
        beacon.restore(savedEmergency(format: 2))

        XCTAssertTrue(beacon.emergencyState.isActive)
        XCTAssertTrue(beacon.isBroadcasting)
        XCTAssertEqual(beacon.emergencyState.broadcastCount, 4, "nobody to send it to yet")
        XCTAssertTrue(emergencyFrames().isEmpty)

        connectAndWait()

        waitUntil("the restored alert to reach the server once a link is up") { !frames(ofType: "b-a-o-tbl").isEmpty }
        XCTAssertEqual(frames(ofType: "b-a-o-tbl").first?.uid, alertUID)
        XCTAssertEqual(beacon.emergencyState.broadcastCount, 5)
    }

    func testACancelAfterARestoreEndsTheSameAlert() throws {
        connectAndWait()
        waitUntil("the app to publish the link") { service.isConnected }
        beacon.restore(savedEmergency(format: 2))
        waitUntil("the restored alert") { !frames(ofType: "b-a-o-tbl").isEmpty }

        beacon.cancelEmergency()

        waitUntil("the cancel") { !frames(ofType: "b-a-o-can").isEmpty }
        let frame = try XCTUnwrap(frames(ofType: "b-a-o-can").first)
        XCTAssertEqual(frame.uid, alertUID)
        XCTAssertEqual(try event(of: frame).first("emergency")?.attributes["cancel"], "true")
        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertFalse(beacon.isBroadcasting)
        XCTAssertEqual(savedState, .inactive, "and it does not come back at the next launch")
    }

    func testAnEmergencyWithNoFormatThatHadSentSomethingResumes() throws {
        // The builds that could not send never counted a broadcast: this one did, so it is real.
        connectAndWait()
        waitUntil("the app to publish the link") { service.isConnected }

        beacon.restore(savedEmergency(format: nil, count: 3))

        XCTAssertTrue(beacon.emergencyState.isActive)
        XCTAssertEqual(beacon.emergencyState.broadcastCount, 4)
        waitUntil("the alert") { !frames(ofType: "b-a-o-tbl").isEmpty }
        XCTAssertEqual(frames(ofType: "b-a-o-tbl").first?.uid, alertUID)
        XCTAssertNotEqual(beacon.lastBroadcastStatus, EmergencyState.leftoverNote)
    }

    func testALeftoverThatWasNeverSentIsClearedAndSendsNothing() throws {
        connectAndWait()
        waitUntil("the app to publish the link") { service.isConnected }

        // Saved by a build that could not send: on, no format, nothing ever sent.
        beacon.restore(savedEmergency(format: nil, count: 0))

        observe(for: 3)   // it must stay quiet: with a server connected, the window is the evidence
        XCTAssertTrue(emergencyFrames().isEmpty, "a leftover must never turn into a real alert")
        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertFalse(beacon.isBroadcasting)
        XCTAssertEqual(beacon.lastBroadcastStatus, EmergencyState.leftoverNote)
        XCTAssertEqual(savedState, .inactive, "saved as cleared, so it is not found again at the next launch")
    }

    func testALeftoverStaysQuietWhenALinkComesUpLater() {
        beacon.restore(savedEmergency(format: nil, count: 0))

        connectAndWait()
        observe(for: 2)

        XCTAssertTrue(emergencyFrames().isEmpty)
        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertEqual(beacon.lastBroadcastStatus, EmergencyState.leftoverNote)
    }

    func testAStateSavedByAnOldBuildIsClearedWhenInitReadsIt() throws {
        // Written the way the first builds wrote it: no "format" key, nothing counted as sent.
        let old = #"{"isActive":true,"type":"911 Alert","message":"EMERGENCY - NEED 911","activatedAt":800000000,"broadcastCount":0}"#
        UserDefaults.standard.set(Data(old.utf8), forKey: EmergencyBeaconService.userDefaultsKey)
        connectAndWait()
        waitUntil("the app to publish the link") { service.isConnected }

        beacon.restore(EmergencyBeaconService.savedState())

        observe(for: 1)
        XCTAssertTrue(emergencyFrames().isEmpty)
        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertEqual(savedState, .inactive)
    }

    func testASavedStateThatOwesNothingDoesNothing() {
        connectAndWait()
        waitUntil("the app to publish the link") { service.isConnected }

        beacon.restore(.inactive)

        observe(for: 1)
        XCTAssertTrue(emergencyFrames().isEmpty)
        XCTAssertFalse(beacon.isBroadcasting)
        XCTAssertFalse(beacon.isRetryingCancel)
        XCTAssertEqual(beacon.lastBroadcastStatus, "")
    }

    // MARK: - A cancel that was still owed

    func testACancelThatWasOwedIsSentAtOnceWhenAServerIsAlreadyConnected() throws {
        connectAndWait()
        waitUntil("the app to publish the link") { service.isConnected }

        beacon.restore(.awaitingCancel)

        waitUntil("the cancel") { !frames(ofType: "b-a-o-can").isEmpty }
        let frame = try XCTUnwrap(frames(ofType: "b-a-o-can").first)
        XCTAssertEqual(frame.uid, alertUID)
        XCTAssertEqual(try event(of: frame).first("emergency")?.attributes["cancel"], "true")
        XCTAssertTrue(frames(ofType: "b-a-o-tbl").isEmpty, "a cancel that is owed sends no alert")
        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertNil(beacon.emergencyState.cancelPending)
        XCTAssertFalse(beacon.isRetryingCancel)
        XCTAssertEqual(savedState, .inactive)
    }

    func testACancelThatWasOwedIsSentWhenALinkComesUp() throws {
        beacon.restore(.awaitingCancel)

        XCTAssertFalse(beacon.emergencyState.isActive)
        XCTAssertEqual(beacon.emergencyState.cancelPending, true, "still owed: nobody to send it to yet")
        XCTAssertTrue(beacon.isRetryingCancel)
        XCTAssertFalse(beacon.isBroadcasting)
        XCTAssertEqual(beacon.lastBroadcastStatus, EmergencyBeaconService.cancelPendingStatus)
        XCTAssertTrue(emergencyFrames().isEmpty)

        connectAndWait()

        waitUntil("the cancel to reach the server once a link is up") { !frames(ofType: "b-a-o-can").isEmpty }
        XCTAssertEqual(frames(ofType: "b-a-o-can").first?.uid, alertUID)
        XCTAssertTrue(frames(ofType: "b-a-o-tbl").isEmpty)
        XCTAssertNil(beacon.emergencyState.cancelPending)
        XCTAssertFalse(beacon.isRetryingCancel)
        XCTAssertTrue(beacon.lastBroadcastStatus.hasPrefix("Cancel sent at"), beacon.lastBroadcastStatus)
        XCTAssertEqual(savedState, .inactive)
    }

    // MARK: - Showing it at launch

    func testTheEmergencyScreenIsAskedForOnceAtLaunchForAResumedEmergencyAndForACancelOwed() {
        beacon.restore(savedEmergency(format: 2), atLaunch: true)
        XCTAssertTrue(beacon.launchAttentionPending)
        XCTAssertTrue(beacon.takeLaunchAttention(), "the first time the map asks")
        XCTAssertFalse(beacon.takeLaunchAttention(), "and never again")
        beacon.discardEmergency()

        beacon.restore(.awaitingCancel, atLaunch: true)
        XCTAssertTrue(beacon.takeLaunchAttention())
        XCTAssertFalse(beacon.takeLaunchAttention())
    }

    func testTheEmergencyScreenIsNotAskedForAtLaunchForAnythingElse() {
        beacon.restore(savedEmergency(format: nil, count: 0), atLaunch: true)
        XCTAssertFalse(beacon.takeLaunchAttention(), "a cleared leftover: the note on the Emergency screen is enough")
        XCTAssertEqual(beacon.lastBroadcastStatus, EmergencyState.leftoverNote)

        beacon.restore(.inactive, atLaunch: true)
        XCTAssertFalse(beacon.takeLaunchAttention(), "nothing was left on")
    }

    func testTheEmergencyScreenIsNotAskedForDuringNormalUse() {
        // A restore that is not the launch's (a test's), and an operator raising an emergency, never ask for it.
        beacon.restore(savedEmergency(format: 2))
        XCTAssertFalse(beacon.takeLaunchAttention())
        beacon.discardEmergency()

        beacon.activateEmergency(type: .alert911)
        XCTAssertFalse(beacon.takeLaunchAttention())
        beacon.cancelEmergency()
        XCTAssertFalse(beacon.takeLaunchAttention())
    }
}

// MARK: - The saved state

final class EmergencyStateTests: XCTestCase {

    func testAStateSavedBeforeTheFieldsExistedDecodesWithNeither() throws {
        // Written the way the first builds wrote it: no "format" and no "cancelPending" key.
        let old = #"{"isActive":true,"type":"911 Alert","message":"EMERGENCY - NEED 911","activatedAt":800000000,"broadcastCount":3}"#

        let state = try JSONDecoder().decode(EmergencyState.self, from: Data(old.utf8))

        XCTAssertNil(state.format)
        XCTAssertNil(state.cancelPending)
        XCTAssertTrue(state.isActive)
        XCTAssertEqual(state.broadcastCount, 3)
    }

    func testTheFormatAndAPendingCancelSurviveBeingSavedAndRead() throws {
        var state = EmergencyState.awaitingCancel
        state.format = EmergencyState.currentFormat

        let again = try JSONDecoder().decode(EmergencyState.self, from: JSONEncoder().encode(state))

        XCTAssertEqual(again, state)
        XCTAssertEqual(again.cancelPending, true)
        XCTAssertEqual(again.format, 2)
        XCTAssertFalse(again.isActive)
    }

    func testAnInactiveStateOwesNothingAndAPendingOneIsNotActive() {
        XCTAssertNil(EmergencyState.inactive.cancelPending)
        XCTAssertNil(EmergencyState.inactive.format)
        XCTAssertEqual(EmergencyState.awaitingCancel.cancelPending, true)
        XCTAssertFalse(EmergencyState.awaitingCancel.isActive)
        XCTAssertEqual(EmergencyState.awaitingCancel.broadcastCount, 0)
    }
}

// MARK: - What to do with an emergency saved by the last run

final class EmergencyRestoreRuleTests: XCTestCase {

    private let activated = Date(timeIntervalSince1970: 1_800_000_000)

    private func saved(active: Bool = true, format: Int?, count: Int = 4) -> EmergencyState {
        EmergencyState(
            isActive: active, type: "911 Alert", message: "Down and need help",
            activatedAt: activated, lastBroadcast: activated.addingTimeInterval(30),
            broadcastCount: count, format: format)
    }

    func testAnEmergencyThatIsNotOnAndOwesNothingIsLeftAlone() {
        for format in [nil, 1, 2, 3] as [Int?] {
            let state = saved(active: false, format: format)
            XCTAssertEqual(EmergencyState.restoring(state),
                           EmergencyRestore(state: state, resume: false, retryCancel: false, note: nil),
                           "format \(String(describing: format))")
        }
        XCTAssertEqual(EmergencyState.restoring(.inactive),
                       EmergencyRestore(state: .inactive, resume: false, retryCancel: false, note: nil))
    }

    func testACancelThatIsOwedIsRetriedAndNoAlertIsSent() {
        let result = EmergencyState.restoring(.awaitingCancel)

        XCTAssertEqual(result, EmergencyRestore(state: .awaitingCancel, resume: false, retryCancel: true,
                                                note: "Cancelled. The cancel will be sent when a server connection is back."))
        XCTAssertFalse(result.resume, "never an alert for a cancelled emergency")
    }

    func testAnEmergencyOfThisFormatResumesAsItWas() {
        let state = saved(format: EmergencyState.currentFormat)

        let result = EmergencyState.restoring(state)

        XCTAssertEqual(result, EmergencyRestore(state: state, resume: true, retryCancel: false, note: nil))
        XCTAssertEqual(result.state.activatedAt, activated, "the operator's own clock keeps running")
        XCTAssertEqual(result.state.message, "Down and need help")
        XCTAssertEqual(result.state.broadcastCount, 4)
    }

    func testAnEmergencyOfALaterFormatResumesToo() {
        let state = saved(format: 3)
        XCTAssertEqual(EmergencyState.restoring(state), EmergencyRestore(state: state, resume: true, retryCancel: false, note: nil))
    }

    func testAnEmergencyOfThisFormatResumesEvenIfNothingWasSentYet() {
        // Raised, and no server was there to take it: still an emergency the operator raised.
        XCTAssertTrue(EmergencyState.restoring(saved(format: 2, count: 0)).resume)
    }

    func testAnEmergencyWithNoUsableFormatThatHadSentSomethingResumes() {
        // The builds that could not send never counted a broadcast, so a count is proof it was sent.
        for format in [nil, 1, 0, -1] as [Int?] {
            let state = saved(format: format, count: 3)
            XCTAssertEqual(EmergencyState.restoring(state),
                           EmergencyRestore(state: state, resume: true, retryCancel: false, note: nil),
                           "format \(String(describing: format))")
        }
    }

    func testAnEmergencyWithNoUsableFormatAndNothingSentIsALeftoverAndIsCleared() {
        for format in [nil, 1, 0, -1] as [Int?] {
            XCTAssertEqual(EmergencyState.restoring(saved(format: format, count: 0)),
                           EmergencyRestore(state: .inactive, resume: false, retryCancel: false, note: EmergencyState.leftoverNote),
                           "format \(String(describing: format))")
        }
    }

    func testAnActiveStateOwesNoCancel() {
        // Raising an emergency drops a pending cancel, so a state that says both is the emergency.
        var both = saved(format: 2)
        both.cancelPending = true

        let result = EmergencyState.restoring(both)

        XCTAssertTrue(result.resume)
        XCTAssertFalse(result.retryCancel)
        XCTAssertNil(result.state.cancelPending)
    }

    func testTheOperatorIsAskedToLookOnlyWhenThereIsSomethingToDo() {
        XCTAssertTrue(EmergencyState.restoring(saved(format: 2)).needsAttention, "an alert that goes on")
        XCTAssertTrue(EmergencyState.restoring(.awaitingCancel).needsAttention, "a cancel that is owed")
        XCTAssertFalse(EmergencyState.restoring(saved(format: nil, count: 0)).needsAttention, "a cleared leftover")
        XCTAssertFalse(EmergencyState.restoring(.inactive).needsAttention, "nothing")
    }

    func testTheNoteIsOnePlainSentence() {
        let note = EmergencyState.leftoverNote
        XCTAssertEqual(note, "An emergency alert left on by an earlier version of this app was never sent, and has been cleared.")
        XCTAssertTrue(note.hasSuffix("."))
        XCTAssertEqual(note.filter { $0 == "." }.count, 1, "one sentence")
        XCTAssertTrue(note.unicodeScalars.allSatisfy { $0.isASCII })
    }

    func testAnOldSavedStateIsReadByTheCountAlone() throws {
        // Written by a build before the format existed: no "format" key.
        func decode(count: Int) throws -> EmergencyState {
            let old = #"{"isActive":true,"type":"911 Alert","message":"EMERGENCY - NEED 911","activatedAt":800000000,"broadcastCount":\#(count)}"#
            return try JSONDecoder().decode(EmergencyState.self, from: Data(old.utf8))
        }

        XCTAssertTrue(EmergencyState.restoring(try decode(count: 3)).resume)
        XCTAssertFalse(EmergencyState.restoring(try decode(count: 0)).resume)
        XCTAssertEqual(EmergencyState.restoring(try decode(count: 0)).note, EmergencyState.leftoverNote)
    }
}

// MARK: - What the CoT says, with nothing else involved

final class EmergencyCoTTests: XCTestCase {

    private let time = Date(timeIntervalSince1970: 1_800_000_000)

    private func build(
        _ type: EmergencyType,
        message: String = "Down and need help",
        callsign: String = "ALPHA-1",
        selfUID: String = "IOS-1234",
        known: Bool = true
    ) -> String {
        EmergencyBeaconService.buildCoT(
            type: type, message: message, callsign: callsign, selfUID: selfUID,
            latitude: 47.6588, longitude: -117.4260, altitude: 560, positionKnown: known, time: time)
    }

    private func parse(_ xml: String, file: StaticString = #filePath, line: UInt = #line) throws -> EmergencyXML {
        try XCTUnwrap(EmergencyXML(xml), "not well-formed XML: \(xml)", file: file, line: line)
    }

    func testTheUidIsTheOperatorsOwnAndNineOneOne() throws {
        XCTAssertEqual(EmergencyBeaconService.alertUID(selfUID: "IOS-1234"), "IOS-1234-9-1-1")
        for type in EmergencyType.allCases {
            XCTAssertEqual(try parse(build(type)).first("event")?.attributes["uid"], "IOS-1234-9-1-1", type.rawValue)
        }
    }

    func testTheSameInputsMakeTheSameXML() {
        XCTAssertEqual(build(.alert911), build(.alert911))
        XCTAssertEqual(build(.cancel), build(.cancel))
    }

    func testAnAlertHasTheLinkTheContactTheEmergencyAndTheMessage() throws {
        let alert = try parse(build(.alert911))

        XCTAssertEqual(alert.first("event")?.attributes["type"], "b-a-o-tbl")
        XCTAssertEqual(alert.first("event")?.attributes["how"], "h-g-i-g-o")
        XCTAssertEqual(alert.first("link")?.attributes, ["uid": "IOS-1234", "type": "a-f-G-U-C", "relation": "p-p"])
        XCTAssertEqual(alert.first("contact")?.attributes, ["callsign": "ALPHA-1-Alert"])
        XCTAssertEqual(alert.first("emergency")?.attributes, ["type": "911 Alert"])
        XCTAssertEqual(alert.first("emergency")?.text, "ALPHA-1")
        XCTAssertEqual(alert.first("remarks")?.text, "Down and need help")
        XCTAssertEqual(alert.detailChildren, ["link", "contact", "emergency", "remarks"])
    }

    func testTheCancelIsTheEmergencyElementAndNothingElse() throws {
        let cancel = try parse(build(.cancel))

        XCTAssertEqual(cancel.first("event")?.attributes["type"], "b-a-o-can")
        XCTAssertEqual(cancel.first("event")?.attributes["uid"], "IOS-1234-9-1-1")
        XCTAssertEqual(cancel.first("emergency")?.attributes, ["cancel": "true"], "cancel=\"true\" and no type")
        XCTAssertEqual(cancel.first("emergency")?.text, "ALPHA-1")
        XCTAssertEqual(cancel.detailChildren, ["emergency"])
    }

    func testEachTypeHasItsCoTTypeAndItsWireDescription() throws {
        let table: [(EmergencyType, String, String?)] = [
            (.alert911, "b-a-o-tbl", "911 Alert"),
            (.inContact, "b-a-o-opn", "In Contact"),
            (.alert, "b-a-o-pan", "Ring The Bell"),
            (.cancel, "b-a-o-can", nil),
        ]
        for (type, cotType, description) in table {
            XCTAssertEqual(type.cotType, cotType, type.rawValue)
            XCTAssertEqual(type.wireDescription, description, type.rawValue)
            let event = try parse(build(type))
            XCTAssertEqual(event.first("event")?.attributes["type"], cotType, type.rawValue)
            XCTAssertEqual(event.first("emergency")?.attributes["type"], description, type.rawValue)
        }
    }

    func testTheSavedNamesAndTheScreenLabelsAreUnchanged() {
        // The rawValue is saved with the emergency and read back by the screen: it must not move.
        XCTAssertEqual(EmergencyType.allCases.map { $0.rawValue }, ["911 Alert", "In Contact", "Alert", "Cancel"])
        XCTAssertEqual(EmergencyType.allCases.map { $0.displayName }, ["911 Emergency", "In Contact", "Alert", "Cancel Emergency"])
        for type in EmergencyType.allCases {
            XCTAssertEqual(EmergencyType(rawValue: type.rawValue), type)
        }
    }

    func testAKnownPositionIsSentWithItsAccuracyAndNoRemark() throws {
        let alert = try parse(build(.alert911, known: true))

        let point = try XCTUnwrap(alert.first("point"))
        XCTAssertEqual(Double(point.attributes["lat"] ?? ""), 47.6588)
        XCTAssertEqual(Double(point.attributes["lon"] ?? ""), -117.4260)
        XCTAssertEqual(Double(point.attributes["ce"] ?? ""), 9999)
        XCTAssertEqual(Double(point.attributes["le"] ?? ""), 9999)
        XCTAssertEqual(alert.first("remarks")?.text, "Down and need help")
    }

    func testAnUnknownPositionIsMarkedAndTheRemarksSayWithoutANonASCIICharacter() throws {
        let xml = build(.alert911, known: false)
        let alert = try parse(xml)

        let point = try XCTUnwrap(alert.first("point"))
        XCTAssertEqual(Double(point.attributes["ce"] ?? ""), 9_999_999)
        XCTAssertEqual(Double(point.attributes["le"] ?? ""), 9_999_999)
        XCTAssertEqual(alert.first("remarks")?.text, "Down and need help (position unknown, no GPS fix yet)")
        XCTAssertTrue(xml.unicodeScalars.allSatisfy { $0.isASCII }, "nothing but ASCII goes on the wire")
    }

    func testTheEventGoesStaleAfterTwoMinutes() throws {
        let event = try XCTUnwrap(try parse(build(.alert911)).first("event"))

        let start = try XCTUnwrap(CoTXMLBuilder.timestampFormatter.date(from: event.attributes["time"] ?? ""))
        let stale = try XCTUnwrap(CoTXMLBuilder.timestampFormatter.date(from: event.attributes["stale"] ?? ""))
        XCTAssertEqual(start.timeIntervalSince(time), 0, accuracy: 0.001)
        XCTAssertEqual(stale.timeIntervalSince(start), 120, accuracy: 0.001)
        XCTAssertEqual(EmergencyBeaconService.broadcastInterval, 30)
    }

    func testTextFromTheOperatorIsEscaped() throws {
        let callsign = "A&B <\"x\"> 'y'"
        let message = "<script>&"
        for type in [EmergencyType.alert911, .cancel] {
            let alert = try parse(build(type, message: message, callsign: callsign, selfUID: "IOS-<1>&\""))

            XCTAssertEqual(alert.first("emergency")?.text, callsign, type.rawValue)
            XCTAssertEqual(alert.first("event")?.attributes["uid"], "IOS-<1>&\"-9-1-1", type.rawValue)
            if type != .cancel {
                XCTAssertEqual(alert.first("contact")?.attributes["callsign"], callsign + "-Alert")
                XCTAssertEqual(alert.first("link")?.attributes["uid"], "IOS-<1>&\"")
                XCTAssertEqual(alert.first("remarks")?.text, message)
            }
        }
    }
}
