//
//  MissionSyncManager.swift
//  OmniTAKMobile
//
//  Multi-server Mission Sync (ATAK: Data Sync), driven entirely by the real
//  TAK Marti REST API (TAKRestAPIClient) — no simulated handshakes.
//
//  Design (replaces the single-server, stubbed MissionPackageSyncService):
//   - One shared manager so connection state survives screen navigation
//     (the old per-view @StateObject reset to "Disconnected" every time —
//     see iOS issue #10).
//   - Servers come from ServerManager (single source of truth). Every
//     ENABLED TLS server with a client cert participates at once — there is
//     no separate "mission sync server" list to drift out of sync, and the
//     "Test Connection dance" is gone: status is derived from a real probe
//     on refresh, not a one-shot flag.
//   - Per-server sessions sync in parallel; the screen aggregates across all.
//
//  Verified against the 4-server matrix: TAK Server 5.7 (×2), OpenTAKServer
//  1.7.x, and taky 0.10 — including their Marti API dialect differences
//  (taky has no /missions endpoint and a different sync envelope, both
//  tolerated below).
//

import Foundation
import Combine
import os

// MARK: - Per-server status

enum MissionServerStatus: Equatable {
    case checking
    case online
    /// `reason` is the one-line explanation shown on the server row;
    /// `detail` is the full diagnosis (system error codes, what the TLS
    /// handshake saw) for the details sheet, the clipboard and the log (#169).
    case offline(reason: String, detail: String?)

    var isOnline: Bool { if case .online = self { return true } else { return false } }
}

// MARK: - Per-server sync session

struct ServerSyncSession: Identifiable {
    let serverId: UUID
    let serverName: String
    let host: String
    var status: MissionServerStatus
    var missions: [TAKMissionInfo]
    /// Why the mission list is empty or incomplete on a server that is
    /// otherwise online (#219).
    var missionsNotice: String?
    var lastChecked: Date?
    /// How the Marti API was reached when it was not the client certificate
    /// (for example "username and password (8446)", #169).
    var authLabel: String?

    var id: UUID { serverId }
    var isOnline: Bool { status.isOnline }
}

// MARK: - Aggregated rows (across all servers)

struct AggregatedMission: Identifiable {
    let serverId: UUID
    let serverName: String
    let mission: TAKMissionInfo
    var id: String { "\(serverId.uuidString):\(mission.name)" }
}

// MARK: - Manager

@MainActor
final class MissionSyncManager: ObservableObject {
    static let shared = MissionSyncManager()

    /// One session per enabled server, sorted by name.
    @Published private(set) var sessions: [ServerSyncSession] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefresh: Date?

    private static let log = Logger(subsystem: "com.omnitak.mobile", category: "mission.sync")

    private init() {}

    // MARK: Aggregates (what the UI binds to)

    var onlineCount: Int { sessions.filter(\.isOnline).count }
    var enabledCount: Int { sessions.count }

    var allMissions: [AggregatedMission] {
        sessions.flatMap { s in
            s.missions.map { AggregatedMission(serverId: s.serverId, serverName: s.serverName, mission: $0) }
        }
    }

    /// Enabled TLS servers that can authenticate to the Marti API: with a
    /// client certificate, or with a stored username and password, which
    /// reach the API through the enrollment port (#169). Public so the
    /// mission-creation flow (and any future writer) can reuse the same
    /// filter rather than re-deriving it from ServerManager.
    func enabledServers() -> [TAKServer] {
        ServerManager.shared.servers.filter {
            $0.enabled && $0.useTLS && ($0.certificateName != nil || $0.hasStoredCredentials)
        }
    }

    // MARK: Refresh

    /// Refresh every enabled server in parallel. Existing data is preserved
    /// and rows flip to `.checking` while in flight, so the UI never blanks.
    func refreshAll() async {
        let servers = enabledServers()
        guard !servers.isEmpty else {
            sessions = []
            return
        }

        isRefreshing = true
        // Seed/refresh the session list, keeping prior missions visible.
        sessions = servers.map { sv in
            if var existing = sessions.first(where: { $0.serverId == sv.id }) {
                existing.status = .checking
                return existing
            }
            return ServerSyncSession(serverId: sv.id, serverName: sv.name, host: sv.host,
                                     status: .checking, missions: [], lastChecked: nil)
        }

        let results = await withTaskGroup(of: ServerSyncSession.self) { group -> [ServerSyncSession] in
            for sv in servers {
                group.addTask { await MissionSyncManager.sync(server: sv) }
            }
            var out: [ServerSyncSession] = []
            for await session in group { out.append(session) }
            return out
        }

        sessions = results.sorted { $0.serverName.localizedCaseInsensitiveCompare($1.serverName) == .orderedAscending }
        isRefreshing = false
        lastRefresh = Date()
    }

    /// Refresh a single server (e.g. after toggling it on, or pull-to-refresh on its row).
    func refresh(serverId: UUID) async {
        guard let sv = enabledServers().first(where: { $0.id == serverId }) else { return }
        if let idx = sessions.firstIndex(where: { $0.serverId == serverId }) {
            sessions[idx].status = .checking
        }
        let updated = await MissionSyncManager.sync(server: sv)
        if let idx = sessions.firstIndex(where: { $0.serverId == serverId }) {
            sessions[idx] = updated
        } else {
            sessions.append(updated)
            sessions.sort { $0.serverName.localizedCaseInsensitiveCompare($1.serverName) == .orderedAscending }
        }
    }

    // MARK: Per-server sync (real Marti API)

    /// Probe + fetch one server. Connection status is derived from a live
    /// reachability check, not persisted — so it always reflects reality.
    /// A server without the Mission API (taky) stays online and says so.
    static func sync(server: TAKServer) async -> ServerSyncSession {
        let client = TAKRestAPIClient()

        var session = ServerSyncSession(
            serverId: server.id, serverName: server.name, host: server.host,
            status: .checking, missions: [], lastChecked: Date()
        )

        do {
            // Certificate port first; username/password on the enrollment
            // port when that is refused and credentials are stored (#169).
            let mode = try await client.connect(to: server)
            session.status = .online
            session.authLabel = mode.usesCredentials ? mode.label : nil
            if mode.usesCredentials {
                log.notice("mission sync: \(server.name, privacy: .public) reached the Marti API with \(mode.label, privacy: .public)")
            }
        } catch {
            let (reason, detail) = describe(error)
            session.status = .offline(reason: reason, detail: detail)
            session.lastChecked = Date()
            log.error("mission sync: \(server.name, privacy: .public) offline — \(detail ?? reason, privacy: .public)")
            return session
        }

        do {
            let list = try await client.getMissionList()
            session.missions = list.missions
            session.missionsNotice = notice(for: list)
        } catch TAKAPIError.notFound {
            session.missionsNotice = "This server does not offer the Mission API."
            log.notice("mission sync: \(server.name, privacy: .public) has no Mission API")
        } catch {
            let (reason, detail) = describe(error)
            session.missionsNotice = "Missions could not be loaded: \(reason)"
            log.error("mission sync: \(server.name, privacy: .public) missions failed — \(detail ?? reason, privacy: .public)")
        }
        session.lastChecked = Date()
        log.info("mission sync: \(server.name, privacy: .public) online — \(session.missions.count) missions")
        return session
    }

    private static func notice(for list: TAKMissionList) -> String? {
        var lines: [String] = []
        if let first = list.problems.first {
            lines.append("Missions that could not be read: \(list.problems.count) (\(first))")
        }
        let entries = list.missions.reduce(0) { $0 + $1.unreadableContentCount }
        if entries > 0 {
            lines.append("Mission files that could not be read: \(entries). See the diagnostics log.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The row text and, when the transport layer explained itself, the
    /// full diagnosis for the details sheet.
    static func describe(_ error: Error) -> (reason: String, detail: String?) {
        if let apiErr = error as? TAKAPIError {
            if let failure = apiErr.connectionFailure {
                return (failure.summary, failure.details)
            }
            return (apiErr.errorDescription ?? String(describing: apiErr), nil)
        }
        return ((error as NSError).localizedDescription, nil)
    }
}
