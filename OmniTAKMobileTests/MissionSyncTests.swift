//
//  MissionSyncTests.swift
//  OmniTAKMobileTests
//
//  #219 — a mission with files must decode, one unreadable entry must not
//  empty the list, and a failed mission request must be reported instead of
//  showing as "no missions".
//
//  The JSON below follows TAK Server's Mission API as the issue describes it.
//  It is hand-written, not captured from a server.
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
        XCTAssertTrue(TAKService.shared.cotEvents.filter { $0.uid.hasPrefix("m-219-") }.allSatisfy { $0.mission == key })
        XCTAssertEqual(store.itemCounts[key], 2)
        XCTAssertEqual(secrets.stored[key], MissionSecret(token: "tok-9", password: "pw"))

        let put = try XCTUnwrap(loopback.requests.first { $0.method == "PUT" })
        XCTAssertEqual(put.query["uid"], "IOS-TEST")
        XCTAssertEqual(put.headers["missionpassword"], "pw")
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
        } catch {}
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
}
