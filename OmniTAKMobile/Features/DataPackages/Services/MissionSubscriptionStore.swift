//
//  MissionSubscriptionStore.swift
//  OmniTAKMobile
//
//  Mission Sync subscriptions (#219): subscribe to a server mission, put its
//  items on the map, and load them again after a restart or reconnect.
//
//  The list of subscriptions is kept in preferences; mission tokens and
//  passwords are kept in the keychain.
//

import Foundation
import Combine
import Security
import os

struct MissionSubscription: Codable, Equatable, Identifiable {
    let serverId: UUID
    let name: String

    var id: String { Self.key(serverId: serverId, name: name) }

    /// A mission is identified by server plus name.
    static func key(serverId: UUID, name: String) -> String { "\(serverId.uuidString):\(name)" }
}

struct MissionSecret: Codable, Equatable {
    var token: String?
    var password: String?
}

protocol MissionSecretStoring: AnyObject {
    func read(_ key: String) -> MissionSecret?
    func write(_ secret: MissionSecret, for key: String)
    func remove(_ key: String)
}

final class KeychainMissionSecretStore: MissionSecretStoring {
    private func item(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.omnitak.mobile.mission-subscriptions",
         kSecAttrAccount as String: key]
    }

    func read(_ key: String) -> MissionSecret? {
        var query = item(key)
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(MissionSecret.self, from: data)
    }

    func write(_ secret: MissionSecret, for key: String) {
        guard let data = try? JSONEncoder().encode(secret) else { return }
        let values: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        if SecItemUpdate(item(key) as CFDictionary, values as CFDictionary) == errSecItemNotFound {
            SecItemAdd(item(key).merging(values) { _, new in new } as CFDictionary, nil)
        }
    }

    func remove(_ key: String) {
        SecItemDelete(item(key) as CFDictionary)
    }
}

/// Turns a mission's `/cot` response into map events.
enum MissionCoT {
    /// The events that can be shown as map points, and how many could not.
    static func events(from xml: String) -> (events: [CoTEvent], skipped: Int) {
        guard let pattern = try? NSRegularExpression(pattern: "<event[\\s>].*?</event>",
                                                     options: .dotMatchesLineSeparators) else { return ([], 0) }
        var events: [CoTEvent] = []
        var skipped = 0
        for match in pattern.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)) {
            guard let range = Range(match.range, in: xml) else { continue }
            switch CoTMessageParser.parse(xml: String(xml[range])) {
            case .positionUpdate(let event), .waypoint(let event): events.append(event)
            default: skipped += 1
            }
        }
        return (events, skipped)
    }
}

@MainActor
final class MissionSubscriptionStore: ObservableObject {
    static let shared = MissionSubscriptionStore()

    @Published private(set) var subscriptions: [MissionSubscription]
    /// Items each subscribed mission has on the map, by subscription id.
    @Published private(set) var itemCounts: [String: Int] = [:]
    /// Why a mission's last load was incomplete, by subscription id.
    @Published private(set) var notices: [String: String] = [:]
    @Published private(set) var busy: Set<String> = []

    private let defaults: UserDefaults
    private let secrets: MissionSecretStoring
    private let serverFor: (UUID) -> TAKServer?
    private let deviceUID: () -> String
    private let service: TAKService
    private var connection: AnyCancellable?
    private var deletions: AnyCancellable?
    private var connected: Set<UUID> = []

    /// Goes up when a mission is unsubscribed. A load that began before then
    /// must not put anything back.
    private var generation: [String: Int] = [:]
    /// The generation each running load belongs to.
    private var loading: [String: Int] = [:]
    /// Requests about one mission go to the server one at a time, in order.
    private var locked: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// The token of a subscription that was given up before it was saved. The
    /// server wants it to end the subscription.
    private var unsavedTokens: [String: String] = [:]

    private static let storageKey = "missionSubscriptions"
    private static let log = Logger(subsystem: "com.omnitak.mobile", category: "mission.subscribe")

    init(defaults: UserDefaults = .standard,
         secrets: MissionSecretStoring = KeychainMissionSecretStore(),
         serverFor: @escaping (UUID) -> TAKServer? = { id in ServerManager.shared.servers.first { $0.id == id } },
         deviceUID: @escaping () -> String = { PositionBroadcastService.shared.userUID },
         service: TAKService = .shared) {
        self.defaults = defaults
        self.secrets = secrets
        self.serverFor = serverFor
        self.deviceUID = deviceUID
        self.service = service
        subscriptions = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([MissionSubscription].self, from: $0) } ?? []
        deletions = NotificationCenter.default.publisher(for: .takServerDeleted)
            .compactMap { $0.object as? UUID }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.forgetServer($0) }
    }

    func isSubscribed(serverId: UUID, name: String) -> Bool {
        subscriptions.contains { $0.serverId == serverId && $0.name == name }
    }

    /// Reload a server's subscribed missions whenever its stream comes up,
    /// which covers both app launch and reconnect.
    func startRestoring() {
        guard connection == nil else { return }
        connection = service.$connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let now = self.service.connectedServerIds
                let added = now.subtracting(self.connected)
                self.connected = now
                for serverId in added {
                    Task { await self.restore(serverId: serverId) }
                }
            }
    }

    func restore(serverId: UUID) async {
        for subscription in subscriptions where subscription.serverId == serverId {
            // The list can change while an earlier mission is loading.
            guard subscriptions.contains(subscription) else { continue }
            do {
                try await subscribe(serverId: serverId, name: subscription.name,
                                    password: secrets.read(subscription.id)?.password)
            } catch {
                guard subscriptions.contains(subscription) else { continue }
                notices[subscription.id] = "Could not reload: \(error.localizedDescription)"
                Self.log.error("mission \(subscription.name, privacy: .public): reload failed — \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Subscribes (or renews a subscription) and loads the mission's items.
    /// Throws when the server refuses the subscription; a failure to load
    /// the items afterwards is reported in `notices` instead. Does nothing
    /// more once the mission is unsubscribed or its server deleted.
    func subscribe(serverId: UUID, name: String, password: String? = nil) async throws {
        let subscription = MissionSubscription(serverId: serverId, name: name)
        let key = subscription.id
        let started = generation[key, default: 0]
        guard loading[key] != started, let server = serverFor(serverId) else { return }
        loading[key] = started
        busy.insert(key)
        await lock(key)
        defer {
            unlock(key)
            if loading[key] == started {
                loading[key] = nil
                busy.remove(key)
            }
        }
        func isCurrent() -> Bool { generation[key, default: 0] == started }
        guard isCurrent() else { return }

        let client = TAKRestAPIClient()
        do {
            _ = try await client.connect(to: server)
            guard isCurrent() else { return }
            let issued = try await client.subscribeMission(name: name, uid: deviceUID(), password: password)
            guard isCurrent() else {
                unsavedTokens[key] = issued
                return
            }
            secrets.write(MissionSecret(token: issued ?? secrets.read(key)?.token, password: password), for: key)
        } catch {
            guard isCurrent() else { return }
            throw error
        }
        if !subscriptions.contains(subscription) {
            subscriptions.append(subscription)
            save()
        }

        do {
            let xml = try await client.getMissionContent(name: name, password: password, token: secrets.read(key)?.token)
            let result = await Task.detached { MissionCoT.events(from: xml) }.value
            guard isCurrent() else { return }
            apply(result, to: subscription, server: server)
        } catch {
            guard isCurrent() else { return }
            notices[key] = "Subscribed, but the items could not be loaded: \(error.localizedDescription)"
            Self.log.error("mission \(name, privacy: .public): load failed — \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Ends the subscription. The device forgets it even when the server
    /// cannot be told, and says so by returning false.
    @discardableResult
    func unsubscribe(serverId: UUID, name: String, keepItems: Bool) async -> Bool {
        let subscription = MissionSubscription(serverId: serverId, name: name)
        let key = subscription.id
        let saved = secrets.read(key)?.token
        forget(subscription, keepItems: keepItems)

        // A load that is still running may be about to subscribe on the server,
        // so the server is told after it.
        await lock(key)
        defer { unlock(key) }
        let token = unsavedTokens.removeValue(forKey: key) ?? saved

        guard let server = serverFor(serverId) else { return false }
        do {
            let client = TAKRestAPIClient()
            _ = try await client.connect(to: server)
            try await client.unsubscribeMission(name: name, uid: deviceUID(), token: token)
            return true
        } catch {
            Self.log.error("mission \(name, privacy: .public): the server was not told of the unsubscribe — \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Forgets every mission of a server that has been deleted, with its
    /// items, passwords and tokens.
    func forgetServer(_ serverId: UUID) {
        for subscription in subscriptions where subscription.serverId == serverId {
            forget(subscription, keepItems: false)
        }
        // One that is still being subscribed for the first time is not in the list.
        for key in loading.keys where key.hasPrefix("\(serverId.uuidString):") {
            generation[key, default: 0] += 1
        }
    }

    /// Subscriptions that no server row lists: the server is offline, switched
    /// off or deleted, or no longer has the mission.
    func unlisted(in sessions: [ServerSyncSession]) -> [MissionSubscription] {
        subscriptions.filter { subscription in
            guard let session = sessions.first(where: { $0.serverId == subscription.serverId }) else { return true }
            return session.status != .checking && !session.missions.contains { $0.name == subscription.name }
        }
    }

    private func forget(_ subscription: MissionSubscription, keepItems: Bool) {
        let key = subscription.id
        generation[key, default: 0] += 1
        busy.remove(key)
        subscriptions.removeAll { $0 == subscription }
        save()
        secrets.remove(key)
        itemCounts[key] = nil
        notices[key] = nil
        if !keepItems {
            var events = service.cotEvents
            Self.remove(key, from: &events)
            service.cotEvents = events
        }
    }

    /// Takes a mission's items out, except those that another mission has or
    /// that were also reported live.
    private static func remove(_ key: String, from events: inout [CoTEvent]) {
        for index in events.indices { events[index].missions.remove(key) }
        events.removeAll { $0.isOnlyFromMission && $0.missions.isEmpty }
    }

    /// Replaces the mission's items on the map with what the server has now.
    /// A uid already on the map from live traffic keeps its position: the live
    /// report is newer.
    private func apply(_ result: (events: [CoTEvent], skipped: Int), to subscription: MissionSubscription, server: TAKServer) {
        let key = subscription.id
        let current = Set(result.events.map(\.uid))
        var events = service.cotEvents
        var gone = events.filter { !current.contains($0.uid) }
        Self.remove(key, from: &gone)
        events = gone + events.filter { current.contains($0.uid) }

        var positions = Dictionary(events.enumerated().map { ($1.uid, $0) }, uniquingKeysWith: { first, _ in first })
        for var event in result.events {
            // A device's position is as old as its report, not as this download.
            // A point someone placed does not age, so it gets no time.
            event.receivedAt = event.how?.lowercased().hasPrefix("m-") == true ? min(event.time, Date()) : nil
            event.source = .takServer("\(server.name) · \(subscription.name)")
            event.missions = [key]
            event.isOnlyFromMission = true
            if let index = positions[event.uid] {
                if events[index].isOnlyFromMission {
                    event.missions.formUnion(events[index].missions)
                    events[index] = event
                } else {
                    events[index].missions.insert(key)
                }
            } else {
                positions[event.uid] = events.count
                events.append(event)
            }
        }
        service.cotEvents = events
        itemCounts[key] = current.count
        notices[key] = result.skipped > 0
            ? "Items that cannot be shown on the map yet: \(result.skipped)"
            : nil
    }

    private func lock(_ key: String) async {
        if locked.insert(key).inserted { return }
        await withCheckedContinuation { waiting[key, default: []].append($0) }
    }

    /// Hands over to the next in line, or frees the mission.
    private func unlock(_ key: String) {
        if var line = waiting[key], !line.isEmpty {
            let next = line.removeFirst()
            waiting[key] = line.isEmpty ? nil : line
            next.resume()
        } else {
            locked.remove(key)
        }
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(subscriptions), forKey: Self.storageKey)
    }
}
