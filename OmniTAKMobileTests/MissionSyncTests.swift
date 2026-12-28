//
//  MissionSyncTests.swift
//  OmniTAKMobileTests
//
//  #219 — a mission with files must decode, one unreadable entry must not
//  empty the list, and a failed mission request must be reported instead of
//  showing as "no missions".
//
//  The JSON in this file follows TAK Server's Mission API as the issue
//  describes it and is hand-written. The replies in Fixtures/TAKServer-5.6 are
//  saved from a TAK Server 5.6 (the subscription token is redacted).
//

import XCTest
@testable import OmniTAK

@MainActor
final class MissionSyncTests: XCTestCase {

    private var servers: [LoopbackMartiServer] = []

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers.removeAll()
        super.tearDown()
    }

    private func start(missions: (Int, String)? = nil, packages: (Int, String)? = nil) throws -> TAKServer {
        let loopback = LoopbackMartiServer(identity: try TAKTLSClientCertificateRequiredTests.importServerIdentity(),
                                           auth: .basic(username: "u", password: "p"))
        loopback.oauthEnabled = false
        if let missions { loopback.overrides["/Marti/api/missions"] = missions }
        if let packages { loopback.overrides["/Marti/api/sync/search"] = packages }
        let port = try loopback.start()
        servers.append(loopback)

        var server = TAKServer(name: "Loopback", host: "127.0.0.1", port: 8089, protocolType: "ssl", useTLS: true)
        server.username = "u"
        server.password = "p"
        server.enrollmentPort = port
        server.allowUntrustedTLS = true
        return server
    }

    private func decodeMission(_ json: String) throws -> TAKMissionInfo {
        try JSONDecoder().decode(TAKMissionInfo.self, from: Data(json.utf8))
    }

    private let nested = """
    {"name":"alpha","createTime":"2026-12-01T10:00:00.000Z","contents":[
      {"data":{"hash":"abc123","name":"plan.kml","mimeType":"application/vnd.google-earth.kml+xml",
               "size":2048,"submitter":"viper","submissionTime":"2026-12-01T10:00:00Z","keywords":[]},
       "timestamp":"2026-12-01T10:05:00.000Z","creatorUid":"ANDROID-1"}]}
    """

    // MARK: Decoding

    func testContentNestedUnderDataDecodes() throws {
        let content = try XCTUnwrap(decodeMission(nested).contents?.first)
        XCTAssertEqual(content.hash, "abc123")
        XCTAssertEqual(content.name, "plan.kml")
        XCTAssertEqual(content.size, 2048)
        XCTAssertEqual(content.creatorUid, "ANDROID-1")
        XCTAssertNotNil(content.timestamp)
        XCTAssertNotNil(content.submissionTime)
    }

    func testFlatContentStillDecodes() throws {
        let mission = try decodeMission(#"{"name":"b","contents":[{"hash":"h","name":"n"}]}"#)
        XCTAssertEqual(mission.contents?.map(\.name), ["n"])
        XCTAssertEqual(mission.unreadableContentCount, 0)
    }

    func testNumericTimesDecode() throws {
        let mission = try decodeMission(#"{"name":"c","createTime":1000000,"uids":[{"data":"u1","timestamp":2000000}]}"#)
        XCTAssertEqual(mission.createTime, Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(mission.uids?.first?.timestamp, Date(timeIntervalSince1970: 2000))
    }

    func testUnreadableContentEntryKeepsTheMission() throws {
        let mission = try decodeMission(#"{"name":"d","contents":[{"data":{"name":"no hash"}},{"hash":"h","name":"ok"}]}"#)
        XCTAssertEqual(mission.contents?.map(\.name), ["ok"])
        XCTAssertEqual(mission.unreadableContentCount, 1)
    }

    // MARK: Against a server

    func testOneBadMissionDoesNotHideTheOthers() async throws {
        let server = try start(missions: (200, "{\"version\":\"3\",\"data\":[{\"description\":\"no name\"},\(nested)]}"))
        let session = await MissionSyncManager.sync(server: server)
        XCTAssertTrue(session.isOnline)
        XCTAssertEqual(session.missions.map(\.name), ["alpha"])
        XCTAssertTrue(session.missionsNotice?.contains("could not be read: 1") == true, session.missionsNotice ?? "nil")
    }

    func testServerErrorIsReported() async throws {
        let session = await MissionSyncManager.sync(server: try start(missions: (500, "")))
        XCTAssertTrue(session.isOnline)
        XCTAssertTrue(session.missions.isEmpty)
        XCTAssertTrue(session.missionsNotice?.contains("500") == true, session.missionsNotice ?? "nil")
        XCTAssertNotNil(MissionSyncFailureDetail(session: session), "the notice opens the details sheet")
    }

    func testUnreadableResponseIsReported() async throws {
        let session = await MissionSyncManager.sync(server: try start(missions: (200, "<html>login</html>")))
        XCTAssertTrue(session.missionsNotice?.contains("Failed to decode") == true, session.missionsNotice ?? "nil")
    }

    func testServerWithoutMissionAPIStaysOnline() async throws {
        let session = await MissionSyncManager.sync(server: try start(missions: (404, "")))
        XCTAssertTrue(session.isOnline)
        XCTAssertEqual(session.missionsNotice, "This server does not offer the Mission API.")
    }

    func testHealthyServerHasNoNotice() async throws {
        let session = await MissionSyncManager.sync(server: try start())
        XCTAssertEqual(session.missions.map(\.name), ["loopback-mission"])
        XCTAssertNil(session.missionsNotice)
        XCTAssertNil(MissionSyncFailureDetail(session: session))
    }

    // MARK: Server data packages

    func testServerDataPackagesAreListed() async throws {
        let server = try start(packages: (200, #"{"results":[{"hash":"abc","name":"ao.zip","size":10}]}"#))
        let list = await ServerDataPackageStore.list(server: server)
        XCTAssertEqual(list.packages.map(\.name), ["ao.zip"])
        XCTAssertNil(list.notice)
    }

    func testDataPackageListFailureIsReported() async throws {
        let list = await ServerDataPackageStore.list(server: try start(packages: (500, "")))
        XCTAssertTrue(list.packages.isEmpty)
        XCTAssertNotNil(list.notice)
    }

    func testPackageFileNamesStayInsideTheFolder() {
        XCTAssertEqual(ServerDataPackageStore.fileName(for: "ao.zip"), "ao.zip")
        XCTAssertEqual(ServerDataPackageStore.fileName(for: "../../etc/x"), "_.._etc_x.zip")
        XCTAssertEqual(ServerDataPackageStore.fileName(for: ".."), "package.zip")
    }

    func testDownloadRefusesAHashThatIsAPath() async throws {
        let client = TAKRestAPIClient()
        _ = try await client.connect(to: try start())
        do {
            _ = try await client.downloadDataPackage(hash: "../../x")
            XCTFail("a path was accepted as a hash")
        } catch TAKAPIError.downloadFailed {
        }
    }

    // MARK: Subscriptions

    private final class MemorySecrets: MissionSecretStoring {
        var stored: [String: MissionSecret] = [:]
        func read(_ key: String) -> MissionSecret? { stored[key] }
        func write(_ secret: MissionSecret, for key: String) { stored[key] = secret }
        func remove(_ key: String) { stored[key] = nil }
    }

    private let cot = """
    <?xml version="1.0"?><events>
    <event version="2.0" uid="m-219-a" type="a-f-G" how="h-e" time="2026-12-01T10:00:00Z" start="2026-12-01T10:00:00Z" stale="2026-12-01T11:00:00Z">
      <point lat="47.1" lon="-122.1" hae="0" ce="9999999" le="9999999"/><detail><contact callsign="Alpha"/></detail></event>
    <event version="2.0" uid="m-219-b" type="b-m-p-w" how="h-e" time="2026-12-01T10:00:00Z" start="2026-12-01T10:00:00Z" stale="2026-12-01T11:00:00Z">
      <point lat="47.2" lon="-122.2" hae="0" ce="9999999" le="9999999"/><detail><contact callsign="Bravo"/></detail></event>
    <event version="2.0" uid="m-219-c" type="u-d-f" how="h-e" time="2026-12-01T10:00:00Z" start="2026-12-01T10:00:00Z" stale="2026-12-01T11:00:00Z">
      <point lat="47.3" lon="-122.3" hae="0" ce="9999999" le="9999999"/><detail/></event>
    </events>
    """

    /// A store wired to a loopback server that accepts subscriptions.
    private func subscriptionRig(cotStatus: Int = 200) throws
        -> (MissionSubscriptionStore, TAKServer, LoopbackMartiServer, MemorySecrets, UserDefaults) {
        let server = try start()
        let loopback = try XCTUnwrap(servers.last)
        loopback.overrides["/Marti/api/missions/op one/subscription"] = (200, #"{"data":{"token":"tok-9"}}"#)
        loopback.overrides["/Marti/api/missions/op%20one/subscription"] = (200, #"{"data":{"token":"tok-9"}}"#)
        loopback.overrides["/Marti/api/missions/op%20one/cot"] = (cotStatus, cot)
        let secrets = MemorySecrets()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "MissionSyncTests.\(UUID().uuidString)"))
        TAKService.shared.cotEvents.removeAll { $0.uid.hasPrefix("m-219-") }
        let store = MissionSubscriptionStore(defaults: defaults, secrets: secrets,
                                             serverFor: { $0 == server.id ? server : nil },
                                             deviceUID: { "IOS-TEST" })
        return (store, server, loopback, secrets, defaults)
    }

    private var missionUIDs: [String] {
        TAKService.shared.cotEvents.map(\.uid).filter { $0.hasPrefix("m-219-") }.sorted()
    }

    func testMissionCoTKeepsPointsAndCountsTheRest() {
        let result = MissionCoT.events(from: cot)
        XCTAssertEqual(result.events.map(\.uid), ["m-219-a", "m-219-b"])
        XCTAssertEqual(result.skipped, 1)
    }

    func testSubscribePutsTaggedItemsOnTheMapAndIsRemembered() async throws {
        let (store, server, loopback, secrets, defaults) = try subscriptionRig()
        try await store.subscribe(serverId: server.id, name: "op one", password: "pw")

        let key = MissionSubscription.key(serverId: server.id, name: "op one")
        XCTAssertEqual(missionUIDs, ["m-219-a", "m-219-b"])
        XCTAssertTrue(TAKService.shared.cotEvents.filter { $0.uid.hasPrefix("m-219-") }.allSatisfy { $0.missions == [key] })
        XCTAssertEqual(store.itemCounts[key], 2)
        XCTAssertEqual(secrets.stored[key], MissionSecret(token: "tok-9", password: "pw"))

        let put = try XCTUnwrap(loopback.requests.first { $0.method == "PUT" })
        XCTAssertEqual(put.query["uid"], "IOS-TEST")
        XCTAssertEqual(put.query["password"], "pw")
        let get = try XCTUnwrap(loopback.requests.first { $0.path.hasSuffix("/cot") })
        XCTAssertEqual(get.headers["missionauthorization"], "Bearer tok-9")

        let reopened = MissionSubscriptionStore(defaults: defaults, secrets: secrets,
                                                serverFor: { _ in server }, deviceUID: { "IOS-TEST" })
        XCTAssertTrue(reopened.isSubscribed(serverId: server.id, name: "op one"))
        TAKService.shared.cotEvents.removeAll { $0.uid.hasPrefix("m-219-") }
        await reopened.restore(serverId: server.id)
        XCTAssertEqual(missionUIDs, ["m-219-a", "m-219-b"], "items come back after a restart")
        _ = await reopened.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
    }

    func testUnsubscribeRemovesTheMissionItems() async throws {
        let (store, server, loopback, secrets, _) = try subscriptionRig()
        try await store.subscribe(serverId: server.id, name: "op one")
        let told = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
        XCTAssertTrue(told)
        XCTAssertEqual(missionUIDs, [])
        XCTAssertTrue(store.subscriptions.isEmpty)
        XCTAssertTrue(secrets.stored.isEmpty)
        XCTAssertTrue(loopback.requests.contains { $0.method == "DELETE" })
    }

    func testUnsubscribeCanKeepTheItems() async throws {
        let (store, server, _, _, _) = try subscriptionRig()
        try await store.subscribe(serverId: server.id, name: "op one")
        _ = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: true)
        XCTAssertEqual(missionUIDs, ["m-219-a", "m-219-b"])
        TAKService.shared.cotEvents.removeAll { $0.uid.hasPrefix("m-219-") }
    }

    func testRefusedSubscriptionIsNotRemembered() async throws {
        let (store, server, loopback, _, _) = try subscriptionRig()
        loopback.overrides["/Marti/api/missions/op%20one/subscription"] = (403, "")
        do {
            try await store.subscribe(serverId: server.id, name: "op one", password: "wrong")
            XCTFail("a refused subscription succeeded")
        } catch TAKAPIError.missionRefused(passwordGiven: true) {
        }
        XCTAssertTrue(store.subscriptions.isEmpty)
        XCTAssertEqual(missionUIDs, [])
    }

    func testFailedItemLoadIsReported() async throws {
        let (store, server, _, _, _) = try subscriptionRig(cotStatus: 500)
        try await store.subscribe(serverId: server.id, name: "op one")
        let key = MissionSubscription.key(serverId: server.id, name: "op one")
        XCTAssertTrue(store.isSubscribed(serverId: server.id, name: "op one"))
        XCTAssertTrue(store.notices[key]?.contains("500") == true, store.notices[key] ?? "nil")
        _ = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
    }

    // MARK: Subscriptions that change while something else happens

    private func event(_ uid: String) -> CoTEvent? { TAKService.shared.cotEvents.first { $0.uid == uid } }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), what)
    }

    /// Unsubscribes while the reply to the first request matching `method` and `suffix` is held back.
    private func unsubscribeDuring(_ method: String, _ suffix: String) async throws {
        let (store, server, loopback, secrets, _) = try subscriptionRig()
        try await store.subscribe(serverId: server.id, name: "op one", password: "pw")
        let before = loopback.requests.count

        let held = DispatchSemaphore(value: 0)
        loopback.beforeReply = { if $0.method == method, $0.path.hasSuffix(suffix) { held.wait() } }
        let reload = Task { await store.restore(serverId: server.id) }
        try await waitUntil("the reload did not start") {
            loopback.requests.dropFirst(before).contains { $0.method == method && $0.path.hasSuffix(suffix) }
        }
        let leave = Task { await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false) }
        try await waitUntil("the subscription is still listed") { store.subscriptions.isEmpty }
        loopback.beforeReply = nil
        held.signal()
        await reload.value
        let told = await leave.value

        XCTAssertTrue(told)
        XCTAssertTrue(store.subscriptions.isEmpty, "the load subscribed again")
        XCTAssertTrue(secrets.stored.isEmpty, "the load saved the password again")
        XCTAssertEqual(missionUIDs, [], "the load put the items back")
        XCTAssertTrue(store.busy.isEmpty)
        XCTAssertEqual(loopback.requests.last { ["PUT", "DELETE"].contains($0.method) }?.method, "DELETE",
                       "the server was left subscribed")
        XCTAssertEqual(loopback.requests.last { $0.method == "DELETE" }?.headers["missionauthorization"], "Bearer tok-9")
    }

    func testUnsubscribingWhileSubscribingIsFinal() async throws { try await unsubscribeDuring("PUT", "/subscription") }
    func testUnsubscribingWhileItemsLoadIsFinal() async throws { try await unsubscribeDuring("GET", "/cot") }

    func testDeletingAServerForgetsItsMissions() async throws {
        let (store, server, _, secrets, defaults) = try subscriptionRig()
        try await store.subscribe(serverId: server.id, name: "op one", password: "pw")
        let suite = try XCTUnwrap(UserDefaults(suiteName: "MissionSyncTests.\(UUID().uuidString)"))

        ServerManager(defaults: suite).deleteServer(server)

        try await waitUntil("the subscription is still there") { store.subscriptions.isEmpty }
        XCTAssertEqual(missionUIDs, [])
        XCTAssertTrue(secrets.stored.isEmpty)
        XCTAssertTrue(MissionSubscriptionStore(defaults: defaults, secrets: secrets).subscriptions.isEmpty)
    }

    func testASubscriptionTheServerDoesNotListCanStillBeFound() async throws {
        let (store, server, _, _, _) = try subscriptionRig()
        try await store.subscribe(serverId: server.id, name: "op one")
        func session(_ status: MissionServerStatus, _ missions: [String]) throws -> ServerSyncSession {
            ServerSyncSession(serverId: server.id, serverName: "s", host: "h", status: status,
                              missions: try missions.map { try decodeMission("{\"name\":\"\($0)\"}") })
        }
        XCTAssertEqual(store.unlisted(in: []).map(\.name), ["op one"], "server switched off")
        XCTAssertEqual(store.unlisted(in: [try session(.offline(reason: "", detail: nil), [])]).count, 1)
        XCTAssertEqual(store.unlisted(in: [try session(.online, ["another"])]).count, 1)
        XCTAssertEqual(store.unlisted(in: [try session(.online, ["op one"])]).count, 0)
        XCTAssertEqual(store.unlisted(in: [try session(.checking, [])]).count, 0, "not known yet")
        _ = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
    }

    func testAReplyWithoutItemsKeepsWhatIsOnTheMap() async throws {
        let (store, server, loopback, _, _) = try subscriptionRig()
        let key = MissionSubscription.key(serverId: server.id, name: "op one")
        try await store.subscribe(serverId: server.id, name: "op one")
        for reply in ["", "<html><body>Sign in</body></html>"] {
            loopback.overrides["/Marti/api/missions/op%20one/cot"] = (200, reply)
            try await store.subscribe(serverId: server.id, name: "op one")
            XCTAssertEqual(missionUIDs, ["m-219-a", "m-219-b"])
            XCTAssertNotNil(store.notices[key])
        }
        // A mission that really is empty.
        for reply in ["<?xml version='1.0'?><events></events>", "<events/>"] {
            try await store.subscribe(serverId: server.id, name: "op one")
            loopback.overrides["/Marti/api/missions/op%20one/cot"] = (200, reply)
            try await store.subscribe(serverId: server.id, name: "op one")
            XCTAssertEqual(missionUIDs, [])
            XCTAssertNil(store.notices[key])
            loopback.overrides["/Marti/api/missions/op%20one/cot"] = (200, cot)
        }
        _ = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
    }

    // MARK: Items on the map

    private func liveEvent(_ uid: String, lat: Double) throws -> CoTEvent {
        let xml = #"<event version="2.0" uid="\#(uid)" type="a-f-G" how="m-g" time="2026-12-01T10:00:00Z" start="2026-12-01T10:00:00Z" stale="2026-12-01T11:00:00Z"><point lat="\#(lat)" lon="1" hae="0" ce="1" le="1"/><detail><contact callsign="Live"/></detail></event>"#
        return try XCTUnwrap(MissionCoT.events(from: xml).events.first)
    }

    func testAnItemSeenLiveBelongsToTheMissionAndSurvivesUnsubscribing() async throws {
        let (store, server, _, _, _) = try subscriptionRig()
        TAKService.shared.cotEvents.append(try liveEvent("m-219-a", lat: 10))
        try await store.subscribe(serverId: server.id, name: "op one")

        let key = MissionSubscription.key(serverId: server.id, name: "op one")
        XCTAssertEqual(store.itemCounts[key], 2)
        XCTAssertEqual(event("m-219-a")?.missions, [key], "the hourly sweep would remove it")
        XCTAssertEqual(event("m-219-a")?.point.lat, 10, "the live report is newer")

        _ = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
        XCTAssertEqual(missionUIDs, ["m-219-a"], "a live contact was removed with the mission")
        XCTAssertEqual(event("m-219-a")?.missions, [])
        TAKService.shared.cotEvents.removeAll { $0.uid.hasPrefix("m-219-") }
    }

    func testAnItemOfTwoMissionsStaysUntilBothAreLeft() async throws {
        let (store, server, loopback, _, _) = try subscriptionRig()
        loopback.overrides["/Marti/api/missions/two/subscription"] = (200, "{}")
        loopback.overrides["/Marti/api/missions/two/cot"] = (200, cot)
        try await store.subscribe(serverId: server.id, name: "op one")
        try await store.subscribe(serverId: server.id, name: "two")
        _ = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
        XCTAssertEqual(missionUIDs, ["m-219-a", "m-219-b"])
        _ = await store.unsubscribe(serverId: server.id, name: "two", keepItems: false)
        XCTAssertEqual(missionUIDs, [])
    }

    func testAMissionsOldPositionShowsItsAgeAndDoesNotExpire() async throws {
        let (store, server, loopback, _, _) = try subscriptionRig()
        loopback.overrides["/Marti/api/missions/op%20one/cot"] =
            (200, "<events>" + cot.components(separatedBy: "<events>")[1].replacingOccurrences(of: #"type="a-f-G" how="h-e""#, with: #"type="a-f-G" how="m-g""#))
        try await store.subscribe(serverId: server.id, name: "op one")

        let old = try XCTUnwrap(event("m-219-a"))
        XCTAssertEqual(old.receivedAt, old.time, "an old position is shown as just received")
        XCTAssertNil(event("m-219-b")?.receivedAt, "a placed point does not age")
        let outcome = ContactMaxAge.evaluate(now: Date(), maxAgeMinutes: 30, selfUID: nil, events: [old], participants: [])
        XCTAssertEqual(outcome, ContactMaxAge.Outcome())
        _ = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
    }

    func testAMissionWaypointMovedByATeammateMoves() async throws {
        let (store, server, _, _, _) = try subscriptionRig()
        try await store.subscribe(serverId: server.id, name: "op one")
        let moved = cot.replacingOccurrences(of: #"lat="47.2""#, with: #"lat="48.5""#)
        let waypoint = try XCTUnwrap(MissionCoT.events(from: moved).events.last)
        CoTEventHandler.shared.configure(takService: .shared, chatManager: .shared)
        CoTEventHandler.shared.handle(event: .waypoint(waypoint))
        try await waitUntil("the waypoint stayed where it was") { self.event("m-219-b")?.point.lat == 48.5 }
        _ = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
        XCTAssertEqual(missionUIDs, [])
    }

    func testAColorAsTextKeepsTheMission() throws {
        let mission = try decodeMission(#"{"name":"c","uids":[{"data":"u1","details":{"type":"a-f-G","color":"-65536"}},{"data":"u2","details":{"color":-1}},{"nodata":1}]}"#)
        XCTAssertEqual(mission.uids?.map(\.data), ["u1", "u2"])
        XCTAssertEqual(mission.uids?.map(\.details?.color), [-65536, -1])
    }

    func testAnApostropheInATextSectionDoesNotDamageTheRest() {
        for text in ["<![CDATA[don't]]>", "<!-- don't -->"] {
            let xml = #"<a x='1'>"# + text + #"<b callsign="A"/></a>"#
            XCTAssertEqual(CoTMessageParser.doubleQuotingAttributes(in: xml), xml.replacingOccurrences(of: "'1'", with: "\"1\""))
        }
    }

    // MARK: Replies saved from TAK Server 5.6

    private func fixture(_ name: String) throws -> String {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/TAKServer-5.6")
        return try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    func testTAKServer56PointsAndWaypointAreRead() throws {
        let result = MissionCoT.events(from: try fixture("mission-points-cot.xml"))
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.events.map(\.uid), ["t219-alpha", "t219-way", "t219-bravo"])
        XCTAssertEqual(result.events.map(\.type), ["a-f-G", "b-m-p-w", "a-h-G"])
        XCTAssertEqual(result.events.map(\.detail.callsign), ["Alpha", "Waypoint One", "Bravo"])
        XCTAssertEqual(result.events.first?.how, "h-g-i-g-o")
        XCTAssertEqual(result.events.first?.point.lat ?? 0, 47.6205, accuracy: 0.00001)
        XCTAssertEqual(result.events.first?.point.lon ?? 0, -122.3493, accuracy: 0.00001)
    }

    func testQuoteRewritingLeavesTextAndDoubleQuotedValuesAlone() {
        XCTAssertEqual(CoTMessageParser.doubleQuotingAttributes(in: #"<a x='1' y="it's" z='say "hi"'>b='c' "d"</a>"#),
                       #"<a x="1" y="it's" z="say &quot;hi&quot;">b='c' "d"</a>"#)
        let plain = #"<a x="it's"/>"#
        XCTAssertEqual(CoTMessageParser.doubleQuotingAttributes(in: plain), plain)
    }

    func testTAKServer56ListIncludesThePasswordMission() async throws {
        let server = try start(missions: (200, try fixture("mission-list.json")))
        let session = await MissionSyncManager.sync(server: server)
        XCTAssertEqual(Set(session.missions.map(\.name)), ["Test Plain", "Test File", "Test Password", "Test Points"])
        XCTAssertEqual(session.missions.filter(\.passwordProtected).map(\.name), ["Test Password"])
        XCTAssertNil(session.missionsNotice)
        let request = try XCTUnwrap(servers.last?.requests.first { $0.path == "/Marti/api/missions" })
        XCTAssertEqual(request.query["passwordProtected"], "true", "the server hides password missions without this")
    }

    func testTAKServer56MissionFileIsRead() throws {
        struct Envelope: Decodable { let data: [TAKMissionInfo] }
        let mission = try XCTUnwrap(JSONDecoder().decode(Envelope.self, from: Data(fixture("mission-with-file.json").utf8)).data.first)
        XCTAssertEqual(mission.contents?.map(\.name), ["notes.txt"])
        XCTAssertEqual(mission.unreadableContentCount, 0)
    }

    func testTAKServer56PasswordMissionSubscribesAndUnsubscribes() async throws {
        let (store, server, loopback, secrets, _) = try subscriptionRig()
        loopback.overrides["/Marti/api/missions/op%20one/subscription"] = (200, try fixture("subscribe-reply.json"))
        try await store.subscribe(serverId: server.id, name: "op one", password: "p&w=1+ #")

        let put = try XCTUnwrap(loopback.requests.first { $0.method == "PUT" })
        XCTAssertEqual(put.query["password"], "p&w=1+ #")
        XCTAssertEqual(secrets.stored[MissionSubscription.key(serverId: server.id, name: "op one")]?.token, "REDACTED")

        let told = await store.unsubscribe(serverId: server.id, name: "op one", keepItems: false)
        XCTAssertTrue(told)
        let delete = try XCTUnwrap(loopback.requests.first { $0.method == "DELETE" })
        XCTAssertEqual(delete.headers["missionauthorization"], "Bearer REDACTED")
        XCTAssertEqual(delete.query["uid"], "IOS-TEST")
        XCTAssertEqual(delete.query["disconnectOnly"], "false", "the server keeps the subscription without this")
        XCTAssertTrue(secrets.stored.isEmpty)
    }

    /// iOS reports the server's 403 this way when a client certificate was used.
    func testRefusalOnACertificateConnectionIsNotACertificateProblem() {
        func failure(_ code: Int) -> TAKAPIError {
            var handshake = TAKTLSHandshakeSnapshot(trustMode: "test")
            handshake.clientIdentity = .presented("me")
            return .connectionFailed(TAKConnectionFailure(error: NSError(domain: NSURLErrorDomain, code: code),
                                                          host: "tak", port: 8443, handshake: handshake))
        }
        XCTAssertTrue(failure(NSURLErrorClientCertificateRequired).isForbiddenAfterConnecting)
        XCTAssertTrue(TAKAPIError.forbidden.isForbiddenAfterConnecting)
        XCTAssertFalse(failure(NSURLErrorNetworkConnectionLost).isForbiddenAfterConnecting)
        XCTAssertFalse(failure(NSURLErrorTimedOut).isForbiddenAfterConnecting)
        let text = TAKAPIError.missionRefused(passwordGiven: true).localizedDescription
        XCTAssertTrue(text.contains("password may be wrong"), text)
        XCTAssertFalse(text.contains("certificate"), text)
    }

    func testTAKServer56ListingShowsOnlyPackages() async throws {
        let reply = try fixture("data-packages.json")
        XCTAssertTrue(reply.contains("notes.txt"), "the saved reply has a file that is not a package")
        let list = await ServerDataPackageStore.list(server: try start(packages: (200, reply)))
        XCTAssertEqual(list.packages.map(\.name), ["Test Package 219.zip"])
        XCTAssertNil(list.notice)
    }
}
