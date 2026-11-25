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
//  These tests never call configure, the same as the app.
//

import XCTest
@testable import OmniTAK

final class EmergencyBeaconServiceTests: XCTestCase {

    private var server: LoopbackTAKServer!
    private var record: TAKServer!
    private let service = TAKService.shared
    private let beacon = EmergencyBeaconService.shared
    private var originalLookup: ((UUID) -> TAKServer?)!
    private var originalEnabled: (() -> [TAKServer])!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // The emergency state is saved across launches. A test host that was
        // left with one active must not start from it.
        beacon.cancelEmergency()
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
        beacon.cancelEmergency()
        service.disconnect()
        service.serverLookup = originalLookup
        service.enabledServers = originalEnabled
        server?.stop()
        server = nil
        record = nil
        super.tearDown()
    }

    private func frames(ofType type: String) -> [LoopbackTAKServer.Frame] {
        server.allFrames.filter { $0.type == type }
    }

    private func connectAndWait() {
        service.connectToServer(record)
        waitUntil("the link to come up") { service.isConnectedTo(serverId: record.id) }
    }

    func testAnAlertReachesTheServerWithoutTheServiceEverBeingConfigured() {
        connectAndWait()

        beacon.activateEmergency(type: .alert911)

        waitUntil("the 911 alert to reach the server") { !frames(ofType: EmergencyType.alert911.cotType).isEmpty }
        let alert = frames(ofType: EmergencyType.alert911.cotType).first
        XCTAssertEqual(alert?.raw.contains("<emergency type=\"911 Alert\">"), true, alert?.raw ?? "no alert frame")
        XCTAssertTrue(beacon.emergencyState.isActive)
        XCTAssertGreaterThanOrEqual(beacon.emergencyState.broadcastCount, 1)
        XCTAssertNotEqual(beacon.lastBroadcastStatus, "Error: TAKService not configured")
    }

    func testCancellingTellsTheServer() {
        connectAndWait()
        beacon.activateEmergency(type: .alert911)
        waitUntil("the 911 alert to reach the server") { !frames(ofType: EmergencyType.alert911.cotType).isEmpty }

        beacon.cancelEmergency()

        waitUntil("the cancellation to reach the server") { !frames(ofType: EmergencyType.cancel.cotType).isEmpty }
        XCTAssertFalse(beacon.emergencyState.isActive)
    }
}
