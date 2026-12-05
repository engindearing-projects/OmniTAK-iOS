//
//  ServiceSendPathTests.swift
//  OmniTAKMobileTests
//
//  Dropped markers against a loopback TAK server, driven through the code the app calls.
//
//  PointDropperService has a configure(takService:) that nothing in the app calls, so it held no TAK
//  service and every broadcast stopped before the socket ("TAKService not configured for
//  broadcasting"). The screens carried on as if the marker had been sent: the Point Drop tool's
//  "Broadcast immediately" switch and the antenna buttons of the marker list did nothing, and a
//  marker dropped with the switch on was listed as SENT whether or not a server had it. The Edit
//  Marker sheet's "Broadcast to TAK Server" switch only set that flag and sent nothing. The drops
//  from the map (the radial menu, Drop Pin, the cursor) were never sent at all, and a Friendly Drop
//  Pin was a Hostile marker with a friendly name.
//
//  These tests never call configure, the same as the app, and read what the server receives with an
//  XML parser.
//

import XCTest
import CoreLocation
@testable import OmniTAK

// MARK: - A loopback server and the app's own TAKService

/// The real TAKService singleton, connected to a loopback TAK server, as the app has it.
class LoopbackSendTestCase: XCTestCase {

    var server: LoopbackTAKServer!
    var record: TAKServer!
    let service = TAKService.shared
    private var originalLookup: ((UUID) -> TAKServer?)!
    private var originalEnabled: (() -> [TAKServer])!

    let spokane = CLLocationCoordinate2D(latitude: 47.6588, longitude: -117.4260)

    override func setUpWithError() throws {
        try super.setUpWithError()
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
        service.disconnect()
        service.serverLookup = originalLookup
        service.enabledServers = originalEnabled
        server?.stop()
        server = nil
        record = nil
        super.tearDown()
    }

    func connectAndWait() {
        service.connectToServer(record)
        waitUntil("the link to come up") { service.isConnectedTo(serverId: record.id) }
    }

    func frames(ofType type: String) -> [LoopbackTAKServer.Frame] {
        server.allFrames.filter { $0.type == type }
    }

    func frames(withUID uid: String) -> [LoopbackTAKServer.Frame] {
        server.allFrames.filter { $0.uid == uid }
    }

    func event(of frame: LoopbackTAKServer.Frame?, file: StaticString = #filePath, line: UInt = #line) throws -> EmergencyXML {
        let raw = try XCTUnwrap(frame, "no frame", file: file, line: line).raw
        return try XCTUnwrap(EmergencyXML(raw), "not well-formed XML: \(raw)", file: file, line: line)
    }

    /// How long after its own time a frame says it goes stale.
    func staleSeconds(of frame: LoopbackTAKServer.Frame?, file: StaticString = #filePath, line: UInt = #line) throws -> TimeInterval {
        let attributes = try event(of: frame, file: file, line: line).first("event")?.attributes ?? [:]
        let time = try XCTUnwrap(CoTXMLBuilder.timestampFormatter.date(from: attributes["time"] ?? ""),
                                 "no time: \(attributes)", file: file, line: line)
        let stale = try XCTUnwrap(CoTXMLBuilder.timestampFormatter.date(from: attributes["stale"] ?? ""),
                                  "no stale: \(attributes)", file: file, line: line)
        return stale.timeIntervalSince(time)
    }
}

// MARK: - Dropped markers

final class MarkerSendTests: LoopbackSendTestCase {

    private let markers = PointDropperService.shared

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Markers are saved across launches: start from none, and from the affiliation the service starts with.
        markers.deleteAllMarkers()
        markers.currentAffiliation = .hostile
    }

    override func tearDown() {
        markers.deleteAllMarkers()
        markers.currentAffiliation = .hostile
        super.tearDown()
    }

    // MARK: - From the map

    /// What the long-press radial menu runs for a drop.
    @discardableResult
    private func dropFromTheRadialMenu(_ affiliation: MarkerAffiliation) -> PointMarker? {
        let done = RadialMenuActionExecutor.execute(
            action: .dropMarker(affiliation),
            context: .empty(at: .zero, coordinate: spokane),
            services: RadialMenuServices(pointDropperService: markers))
        XCTAssertTrue(done)
        return markers.markers.last
    }

    func testAMarkerDroppedFromTheRadialMenuReachesTheServer() throws {
        connectAndWait()

        let marker = try XCTUnwrap(dropFromTheRadialMenu(.friendly))

        waitUntil("the dropped marker to reach the server") { !frames(withUID: marker.uid).isEmpty }
        let frame = frames(withUID: marker.uid).first
        XCTAssertEqual(frame?.type, MarkerAffiliation.friendly.cotType)
        XCTAssertEqual(try event(of: frame).first("point")?.attributes["lat"], "\(spokane.latitude)")
        XCTAssertEqual(markers.getMarker(id: marker.id)?.isBroadcast, true, "the list says SENT")
    }

    func testEveryAffiliationDroppedFromTheRadialMenuIsSentAsItself() throws {
        connectAndWait()

        for affiliation in MarkerAffiliation.allCases {
            // The service starts on Hostile, and a drop of any other kind must not go out as that.
            let marker = try XCTUnwrap(dropFromTheRadialMenu(affiliation))

            waitUntil("the \(affiliation.displayName) marker to reach the server") { !frames(withUID: marker.uid).isEmpty }
            let frame = frames(withUID: marker.uid).first
            XCTAssertEqual(frame?.type, affiliation.cotType, affiliation.displayName)
            XCTAssertEqual(try event(of: frame).first("affiliation")?.attributes["value"], affiliation.rawValue)
            XCTAssertTrue(marker.name.hasPrefix(affiliation.shortCode + "-"), "\(marker.name) is named for what it is")
            XCTAssertEqual(marker.affiliation, affiliation)
        }
    }

    func testDropPinSendsAFriendlyMarkerWithTheCallsignItWasGiven() throws {
        connectAndWait()

        // What the Drop Pin button, the cursor and the bar's shortcut run: Friendly, named FRD-<number>.
        let marker = markers.dropShared(affiliation: .friendly, at: spokane, name: "FRD-1234")

        waitUntil("the pin to reach the server") { !frames(withUID: marker.uid).isEmpty }
        let frame = frames(withUID: marker.uid).first
        XCTAssertEqual(frame?.type, MarkerAffiliation.friendly.cotType)
        XCTAssertEqual(try event(of: frame).first("contact")?.attributes["callsign"], "FRD-1234")
        XCTAssertEqual(marker.affiliation, .friendly, "a Friendly pin is not a Hostile marker with a friendly name")
    }

    // MARK: - From the Point Drop tool

    func testAMarkerDroppedWithThePointDropToolReachesTheServer() throws {
        connectAndWait()

        // The tool's quick drop with "Broadcast immediately" on.
        let marker = markers.quickDrop(at: spokane, broadcast: true)

        waitUntil("the dropped marker to reach the server") { !frames(withUID: marker.uid).isEmpty }
        let frame = frames(withUID: marker.uid).first
        XCTAssertEqual(frame?.type, marker.cotType)
        XCTAssertEqual(try event(of: frame).first("contact")?.attributes["callsign"], marker.name)
        waitUntil("the marker to be marked as sent") { markers.getMarker(id: marker.id)?.isBroadcast == true }
    }

    func testEveryKindOfQuickDropInThePointDropToolIsSent() throws {
        connectAndWait()
        let fema = try XCTUnwrap(FemaIcon.allCases.first)
        let spot = try XCTUnwrap(TAKSpotIcon.allCases.first)
        let twentyFiveTwentyFive = try XCTUnwrap(TAKMarkersIcon.allCases.first)
        let google = try XCTUnwrap(TAKGoogleIcon.allCases.first)

        let dropped = [
            markers.quickDropFema(fema, at: spokane, broadcast: true),
            markers.quickDropTAK(spot, at: spokane, broadcast: true),
            markers.quickDropTAKMarkers(twentyFiveTwentyFive, at: spokane, broadcast: true),
            markers.quickDropTAKGoogle(google, at: spokane, broadcast: true),
            markers.quickDropImported(iconsetPath: "pack-uid/flag", iconName: "flag", at: spokane, broadcast: true),
        ]

        for marker in dropped {
            waitUntil("\(marker.name) to reach the server") { !frames(withUID: marker.uid).isEmpty }
            XCTAssertEqual(frames(withUID: marker.uid).first?.type, marker.cotType, marker.name)
            XCTAssertEqual(markers.getMarker(id: marker.id)?.isBroadcast, true, "\(marker.name) says SENT")
        }
    }

    func testTheRecentMarkersCardsSayBroadcastOnceAServerHasTheMarker() throws {
        connectAndWait()

        let dropped = markers.quickDrop(at: spokane, broadcast: true)
        let older = markers.quickDrop(at: spokane, broadcast: false)
        XCTAssertEqual(markers.recentMarkers.first { $0.id == older.id }?.isBroadcast, false)
        markers.broadcastMarker(older)

        // The cards of the Point Drop tool's recent markers read their own copies.
        XCTAssertEqual(markers.recentMarkers.first { $0.id == dropped.id }?.isBroadcast, true, "dropped with the switch on")
        XCTAssertEqual(markers.recentMarkers.first { $0.id == older.id }?.isBroadcast, true, "sent with the antenna")
    }

    func testTheAntennaButtonSendsAMarkerThatWasDroppedEarlier() throws {
        let marker = markers.quickDrop(at: spokane, broadcast: false)
        XCTAssertFalse(marker.isBroadcast)
        connectAndWait()

        // The antenna button of the marker list and of the recent markers.
        markers.broadcastMarker(marker)

        waitUntil("the marker to reach the server") { !frames(withUID: marker.uid).isEmpty }
        waitUntil("the list to say SENT") { markers.getMarker(id: marker.id)?.isBroadcast == true }
        XCTAssertEqual(markers.broadcastedCount, 1)
    }

    // MARK: - The Edit Marker sheet

    /// A marker that is on the map and has not been sent.
    private func localMarker(name: String? = nil) -> PointMarker {
        let marker = markers.quickDrop(at: spokane, name: name, broadcast: false)
        XCTAssertFalse(marker.isBroadcast)
        return marker
    }

    func testSavingAnEditWithTheBroadcastSwitchOnSendsTheMarker() throws {
        let marker = localMarker()
        connectAndWait()
        var edited = marker
        edited.name = "BRIDGE-OUT"
        edited.remarks = "Washed out"

        // The Edit Marker sheet's Save, with "Broadcast to TAK Server" on.
        markers.saveEdit(edited, share: true)

        waitUntil("the edited marker to reach the server") { !frames(withUID: marker.uid).isEmpty }
        let sent = try event(of: frames(withUID: marker.uid).first)
        XCTAssertEqual(sent.first("contact")?.attributes["callsign"], "BRIDGE-OUT")
        XCTAssertEqual(sent.first("remarks")?.text, "Washed out")
        XCTAssertEqual(markers.getMarker(id: marker.id)?.isBroadcast, true)
        XCTAssertEqual(markers.getMarker(id: marker.id)?.name, "BRIDGE-OUT", "the edit is kept on the phone too")
    }

    func testSavingAnEditWithTheBroadcastSwitchOffSendsNothing() throws {
        let marker = localMarker()
        connectAndWait()
        var edited = marker
        edited.name = "PRIVATE-PLAN"

        markers.saveEdit(edited, share: false)

        observe(for: 1)
        XCTAssertTrue(frames(withUID: marker.uid).isEmpty)
        XCTAssertEqual(markers.getMarker(id: marker.id)?.name, "PRIVATE-PLAN")
        XCTAssertEqual(markers.getMarker(id: marker.id)?.isBroadcast, false)
    }

    func testAnEditOfAMarkerTeammatesHaveIsSentAgainUnderTheSameUid() throws {
        connectAndWait()
        let marker = markers.quickDrop(at: spokane, broadcast: true)
        waitUntil("the marker to reach the server") { frames(withUID: marker.uid).count == 1 }
        var edited = try XCTUnwrap(markers.getMarker(id: marker.id))
        edited.name = "MOVED-ON"

        markers.saveEdit(edited, share: true)

        waitUntil("the edit to reach the server") { frames(withUID: marker.uid).count == 2 }
        let second = try event(of: frames(withUID: marker.uid).last)
        XCTAssertEqual(second.first("contact")?.attributes["callsign"], "MOVED-ON")
        XCTAssertEqual(Set(frames(withUID: marker.uid).compactMap { $0.uid }), [marker.uid], "one marker, one uid: teammates' clients update it in place")
    }

    func testSwitchingBroadcastOnWithNoServerLeavesTheMarkerUnsent() throws {
        let marker = localMarker()

        markers.saveEdit(marker, share: true)

        XCTAssertEqual(markers.getMarker(id: marker.id)?.isBroadcast, false, "no server took it, so it must not say SENT")
        observe(for: 0.5)
        XCTAssertTrue(frames(withUID: marker.uid).isEmpty)
    }

    // MARK: - What teammates keep

    func testADroppedMarkerStaysOnTeammatesMapsForAnHour() throws {
        connectAndWait()

        let marker = markers.quickDrop(at: spokane, broadcast: true)

        waitUntil("the dropped marker to reach the server") { !frames(withUID: marker.uid).isEmpty }
        let seconds = try staleSeconds(of: frames(withUID: marker.uid).first)
        // A short stale makes a teammate's client drop the marker while the operator still sees it.
        XCTAssertGreaterThanOrEqual(seconds, 3600, "stale is \(seconds) s after the event time")
    }

    // MARK: - What stays on the phone

    func testASavedPlaceFromTheCivilianMenuStaysOnThePhone() throws {
        connectAndWait()

        // "Save" in the civilian menu is a private favorite.
        let done = RadialMenuActionExecutor.execute(
            action: .custom("save_location"),
            context: .empty(at: .zero, coordinate: spokane),
            services: RadialMenuServices(pointDropperService: markers))
        XCTAssertTrue(done)

        let saved = try XCTUnwrap(markers.markers.last)
        // Nothing to wait for: the claim is that it does not go out.
        observe(for: 1)
        XCTAssertTrue(frames(withUID: saved.uid).isEmpty, "a private favorite must not reach the team")
        XCTAssertFalse(markers.getMarker(id: saved.id)?.isBroadcast ?? true)
    }

    func testAMarkerDroppedWithNoServerIsKeptOnThePhoneAndNotCountedAsSent() throws {
        XCTAssertFalse(service.isConnectedTo(serverId: record.id))

        let marker = markers.quickDrop(at: spokane, broadcast: true)

        XCTAssertNotNil(markers.getMarker(id: marker.id), "the marker is on the map")
        XCTAssertEqual(markers.getMarker(id: marker.id)?.isBroadcast, false, "it was not sent, so it must not say SENT")
        XCTAssertEqual(markers.broadcastedCount, 0)
        observe(for: 0.5)
        XCTAssertTrue(frames(withUID: marker.uid).isEmpty)

        // The link comes up, and the operator presses the antenna.
        connectAndWait()
        markers.broadcastMarker(marker)

        waitUntil("the marker to reach the server") { !frames(withUID: marker.uid).isEmpty }
        XCTAssertEqual(markers.getMarker(id: marker.id)?.isBroadcast, true)
    }
}
