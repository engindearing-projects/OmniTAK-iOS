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
    private var connected: Set<UUID> = []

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
            do {
                try await subscribe(serverId: serverId, name: subscription.name,
                                    password: secrets.read(subscription.id)?.password)
            } catch {
                notices[subscription.id] = "Could not reload: \(error.localizedDescription)"
                Self.log.error("mission \(subscription.name, privacy: .public): reload failed — \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Subscribes (or renews a subscription) and loads the mission's items.
    /// Throws when the server refuses the subscription; a failure to load
    /// the items afterwards is reported in `notices` instead.
    func subscribe(serverId: UUID, name: String, password: String? = nil) async throws {
        let subscription = MissionSubscription(serverId: serverId, name: name)
        guard !busy.contains(subscription.id), let server = serverFor(serverId) else { return }
        busy.insert(subscription.id)
        defer { busy.remove(subscription.id) }

        let client = TAKRestAPIClient()
        _ = try await client.connect(to: server)
        let token = try await client.subscribeMission(name: name, uid: deviceUID(), password: password)
            ?? secrets.read(subscription.id)?.token

        secrets.write(MissionSecret(token: token, password: password), for: subscription.id)
        if !subscriptions.contains(subscription) {
            subscriptions.append(subscription)
            save()
        }

        do {
            let xml = try await client.getMissionContent(name: name, password: password, token: token)
            guard subscriptions.contains(subscription) else { return }
            apply(MissionCoT.events(from: xml), to: subscription, server: server)
        } catch {
            notices[subscription.id] = "Subscribed, but the items could not be loaded: \(error.localizedDescription)"
            Self.log.error("mission \(name, privacy: .public): load failed — \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Ends the subscription. The device forgets it even when the server
    /// cannot be told, and says so by returning false.
    @discardableResult
    func unsubscribe(serverId: UUID, name: String, keepItems: Bool) async -> Bool {
        let subscription = MissionSubscription(serverId: serverId, name: name)
        subscriptions.removeAll { $0 == subscription }
        save()
        let token = secrets.read(subscription.id)?.token
        secrets.remove(subscription.id)
        itemCounts[subscription.id] = nil
        notices[subscription.id] = nil
        if !keepItems {
            service.cotEvents.removeAll { $0.mission == subscription.id }
        }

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

    /// Replaces the mission's items on the map with what the server has now.
    /// A uid already on the map from live traffic is left alone: the live
    /// report is newer, and unsubscribing must not remove it.
    private func apply(_ result: (events: [CoTEvent], skipped: Int), to subscription: MissionSubscription, server: TAKServer) {
        var events = service.cotEvents
        events.removeAll { $0.mission == subscription.id }
        var present = Set(events.map(\.uid))
        var added = 0
        for var event in result.events where !present.contains(event.uid) {
            event.mission = subscription.id
            event.receivedAt = Date()
            event.source = .takServer("\(server.name) · \(subscription.name)")
            events.append(event)
            present.insert(event.uid)
            added += 1
        }
        service.cotEvents = events
        itemCounts[subscription.id] = added
        notices[subscription.id] = result.skipped > 0
            ? "Items that cannot be shown on the map yet: \(result.skipped)"
            : nil
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(subscriptions), forKey: Self.storageKey)
    }
}
