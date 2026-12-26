//
//  MissionSyncView.swift
//  OmniTAKMobile
//
//  Multi-server Mission Sync UI, bound to MissionSyncManager (no stubs).
//  Shows every enabled server's live status and an aggregated list of
//  missions across all of them (server data packages are in
//  the Data Packages tool). Replaces the single-server,
//  stubbed MissionPackageSyncView (iOS issue #10).
//

import SwiftUI
import UIKit

struct MissionSyncView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var manager = MissionSyncManager.shared
    /// The offline server whose full diagnosis is open (#169).
    @State private var failureDetail: MissionSyncFailureDetail?
    @ObservedObject private var subscriptions = MissionSubscriptionStore.shared
    /// The mission whose password is being asked for, or that is being left.
    @State private var passwordFor: AggregatedMission?
    @State private var leaving: MissionSubscription?
    @State private var password = ""
    @State private var subscribeError: String?

    private let accent = Color(hex: "#00BCD4")

    var body: some View {
        NavigationView {
            ZStack {
                Color.black.ignoresSafeArea()
                content
            }
            .navigationTitle("Mission Sync (Data Sync)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") { dismiss() }.foregroundColor(accent)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await manager.refreshAll() }
                    } label: {
                        if manager.isRefreshing {
                            ProgressView().tint(accent)
                        } else {
                            Image(systemName: "arrow.clockwise").foregroundColor(accent)
                        }
                    }
                    .disabled(manager.isRefreshing)
                }
            }
        }
        .sheet(item: $failureDetail) { detail in
            MissionSyncFailureDetailView(detail: detail) {
                Task { await manager.refresh(serverId: detail.serverId) }
            }
        }
        .task { await manager.refreshAll() }
        .alert("Mission password", isPresented: isShowing($passwordFor), presenting: passwordFor) { item in
            SecureField("Password", text: $password)
            Button("Subscribe") { subscribe(item, password: password) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(item.mission.name)
        }
        .confirmationDialog(leaving?.name ?? "", isPresented: isShowing($leaving),
                            titleVisibility: .visible, presenting: leaving) { item in
            Button("Reload items") { Task { await subscriptions.restore(serverId: item.serverId) } }
            Button("Unsubscribe and remove items", role: .destructive) { unsubscribe(item, keepItems: false) }
            Button("Unsubscribe and keep items") { unsubscribe(item, keepItems: true) }
        }
        .alert("Mission Sync", isPresented: isShowing($subscribeError), presenting: subscribeError) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
        // Surface a newly-created mission immediately, without the user
        // pulling-to-refresh. MissionCreationSheet posts this notification
        // on success (iOS issue #14 MVP).
        .onReceive(NotificationCenter.default.publisher(for: .missionCreated)) { _ in
            Task { await manager.refreshAll() }
        }
    }

    @ViewBuilder
    private var content: some View {
        // During the very first refresh (sessions empty + isRefreshing), show a
        // loading indicator instead of the "No servers enabled" empty-state.
        // This eliminates the blank-page flash on first open (iOS #10 sub-issue 2).
        if manager.isRefreshing && manager.enabledCount == 0 && unlisted.isEmpty {
            initialLoadingView
        } else if manager.enabledCount == 0 && unlisted.isEmpty {
            emptyState
        } else {
            List {
                serversSection
                if !manager.allMissions.isEmpty { missionsSection }
                if !unlisted.isEmpty { unlistedSection }
            }
            .listStyle(.insetGrouped)
            .refreshable { await manager.refreshAll() }
        }
    }

    private var initialLoadingView: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(accent)
                .scaleEffect(1.4)
            Text("Checking servers…")
                .font(.system(size: 14))
                .foregroundColor(.secondary)
        }
    }

    // MARK: Servers

    private var serversSection: some View {
        Section {
            ForEach(manager.sessions) { s in
                HStack(spacing: 12) {
                    statusDot(s.status)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.serverName).font(.system(size: 15, weight: .semibold)).foregroundColor(.primary)
                        Text(statusLine(s)).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(3)
                        if s.isOnline, let notice = s.missionsNotice {
                            Text(notice).font(.system(size: 12)).foregroundColor(.orange).lineLimit(3)
                        }
                    }
                    Spacer()
                    if s.isOnline {
                        Text("\(s.missions.count) mission\(s.missions.count == 1 ? "" : "s")")
                            .font(.system(size: 12, weight: .medium)).foregroundColor(accent)
                        if s.missionsNotice != nil {
                            Image(systemName: "exclamationmark.triangle").foregroundColor(.orange).font(.system(size: 15))
                        }
                    } else if case .offline = s.status {
                        // Tap for the full diagnosis (system error, handshake facts).
                        Image(systemName: "info.circle").foregroundColor(accent).font(.system(size: 15))
                    }
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
                .onTapGesture {
                    if let detail = MissionSyncFailureDetail(session: s) {
                        failureDetail = detail
                    } else {
                        Task { await manager.refresh(serverId: s.serverId) }
                    }
                }
            }
        } header: {
            HStack {
                Text("SERVERS")
                Spacer()
                Text("\(manager.onlineCount)/\(manager.enabledCount) online")
            }
        }
    }

    private func statusDot(_ status: MissionServerStatus) -> some View {
        Group {
            switch status {
            case .checking: ProgressView().scaleEffect(0.7).frame(width: 12, height: 12)
            case .online:   Circle().fill(Color.green).frame(width: 10, height: 10)
            case .offline:  Circle().fill(Color.red).frame(width: 10, height: 10)
            }
        }
        .frame(width: 16)
    }

    private func statusLine(_ s: ServerSyncSession) -> String {
        switch s.status {
        case .checking: return "\(s.host) — checking…"
        case .online:   return s.authLabel.map { "\(s.host) · \($0)" } ?? s.host
        case .offline(let reason, _): return reason
        }
    }

    // MARK: Missions (aggregated across servers)

    private var missionsSection: some View {
        Section("MISSIONS (\(manager.allMissions.count))") {
            ForEach(sortedMissions) { item in
                Button { tapped(item) } label: { missionRow(item) }
                    .buttonStyle(.plain)
            }
        }
    }

    private var unlisted: [MissionSubscription] { subscriptions.unlisted(in: manager.sessions) }

    /// Subscriptions the lists above do not show, so that they can still be ended.
    private var unlistedSection: some View {
        Section("SUBSCRIBED, NOT AVAILABLE NOW (\(unlisted.count))") {
            ForEach(unlisted) { item in
                Button { leaving = item } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Image(systemName: "checkmark.circle").foregroundColor(.secondary)
                            Text(item.name).font(.system(size: 15, weight: .medium)).foregroundColor(.primary)
                            Spacer()
                            if let server = ServerManager.shared.servers.first(where: { $0.id == item.serverId }) {
                                serverBadge(server.name)
                            }
                        }
                        subscriptionLines(item.id)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Items on the map, and why the last load was incomplete.
    @ViewBuilder
    private func subscriptionLines(_ key: String) -> some View {
        if let count = subscriptions.itemCounts[key] {
            Text("Subscribed · \(count) item\(count == 1 ? "" : "s") on the map")
                .font(.system(size: 11)).foregroundColor(accent)
        }
        if let notice = subscriptions.notices[key] {
            Text(notice).font(.system(size: 11)).foregroundColor(.orange)
        }
    }

    /// Subscribed missions first.
    private var sortedMissions: [AggregatedMission] {
        let all = manager.allMissions
        return all.filter(isSubscribed) + all.filter { !isSubscribed($0) }
    }

    private func isSubscribed(_ item: AggregatedMission) -> Bool {
        subscriptions.isSubscribed(serverId: item.serverId, name: item.mission.name)
    }

    private func missionRow(_ item: AggregatedMission) -> some View {
        let key = MissionSubscription.key(serverId: item.serverId, name: item.mission.name)
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                if subscriptions.busy.contains(key) {
                    ProgressView().scaleEffect(0.7)
                } else if isSubscribed(item) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(accent)
                } else if item.mission.passwordProtected {
                    Image(systemName: "lock.fill").foregroundColor(.secondary)
                }
                Text(item.mission.name).font(.system(size: 15, weight: .medium)).foregroundColor(.primary)
                Spacer()
                serverBadge(item.serverName)
            }
            if let desc = item.mission.description, !desc.isEmpty {
                Text(desc).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(2)
            }
            if subscriptions.itemCounts[key] == nil, let n = item.mission.contents?.count, n > 0 {
                Text("\(n) file\(n == 1 ? "" : "s")").font(.system(size: 11)).foregroundColor(accent)
            }
            subscriptionLines(key)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func tapped(_ item: AggregatedMission) {
        if isSubscribed(item) {
            leaving = MissionSubscription(serverId: item.serverId, name: item.mission.name)
        } else if item.mission.passwordProtected {
            password = ""
            passwordFor = item
        } else {
            subscribe(item, password: nil)
        }
    }

    private func subscribe(_ item: AggregatedMission, password: String?) {
        Task {
            do {
                try await subscriptions.subscribe(serverId: item.serverId, name: item.mission.name, password: password)
            } catch {
                subscribeError = "Could not subscribe to \(item.mission.name): \(error.localizedDescription)"
            }
        }
    }

    private func unsubscribe(_ item: MissionSubscription, keepItems: Bool) {
        Task {
            if await !subscriptions.unsubscribe(serverId: item.serverId, name: item.name, keepItems: keepItems) {
                subscribeError = "Unsubscribed on this device, but the server could not be told."
            }
        }
    }

    private func isShowing<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func serverBadge(_ name: String) -> some View {
        Text(name)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.black)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(accent.opacity(0.85))
            .clipShape(Capsule())
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 44)).foregroundColor(.secondary)
            Text("No servers enabled").font(.system(size: 18, weight: .semibold)).foregroundColor(.primary)
            Text("Enable a TLS TAK server with a client certificate or a username and password in Servers, then pull to refresh. Every enabled server syncs here at once.")
                .font(.system(size: 13)).foregroundColor(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
        }
    }
}

// MARK: - Offline server diagnosis (#169)

/// What an offline server row opens: the one-line reason plus the full
/// diagnosis from the transport layer, ready to copy into a bug report.
struct MissionSyncFailureDetail: Identifiable {
    let serverId: UUID
    let serverName: String
    let host: String
    let reason: String
    let detail: String?

    let isOffline: Bool

    var id: UUID { serverId }

    /// Text for the clipboard and the share sheet.
    var shareText: String {
        var lines = ["OmniTAK Mission Sync: \(serverName) \(isOffline ? "is offline" : "reported a problem")"]
        if let detail { lines.append(detail) } else { lines.append("\(host): \(reason)") }
        lines.append("App version: \(Self.appVersion), iOS \(UIDevice.current.systemVersion)")
        return lines.joined(separator: "\n")
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    init?(session: ServerSyncSession) {
        switch session.status {
        case .offline(let reason, let detail):
            self.reason = reason
            self.detail = detail
            isOffline = true
        case .online:
            guard let notice = session.missionsNotice else { return nil }
            reason = notice
            detail = nil
            isOffline = false
        case .checking:
            return nil
        }
        serverId = session.serverId
        serverName = session.serverName
        host = session.host
    }
}

struct MissionSyncFailureDetailView: View {
    let detail: MissionSyncFailureDetail
    let onRetry: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showShare = false
    @State private var copied = false

    private let accent = Color(hex: "#00BCD4")

    var body: some View {
        NavigationView {
            ZStack {
                Color.black.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(detail.reason)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .fixedSize(horizontal: false, vertical: true)

                        if let text = detail.detail {
                            Text("Details")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.secondary)
                            Text(text)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(.white.opacity(0.85))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(10)
                                .background(Color.white.opacity(0.06))
                                .cornerRadius(8)
                        }

                        HStack(spacing: 12) {
                            Button {
                                UIPasteboard.general.string = detail.shareText
                                copied = true
                            } label: {
                                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            }
                            Button {
                                showShare = true
                            } label: {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                            Spacer()
                            Button {
                                onRetry()
                                dismiss()
                            } label: {
                                Label("Retry", systemImage: "arrow.clockwise")
                            }
                        }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(accent)
                    }
                    .padding(16)
                }
            }
            .navigationTitle(detail.serverName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Done") { dismiss() }.foregroundColor(accent)
                }
            }
        }
        .sheet(isPresented: $showShare) {
            MissionSyncShareSheet(activityItems: [detail.shareText])
        }
    }
}

/// System share sheet for the diagnosis text (same pattern as the lasso and
/// data-package share flows).
struct MissionSyncShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
