//
//  ServerDataPackagesView.swift
//  OmniTAKMobile
//
//  Data packages on the connected TAK servers: list, download and import.
//  A data package is a one-time file snapshot; live server missions are in
//  Mission Sync (#219).
//

import SwiftUI
import os

/// What one server's data package listing returned.
struct ServerPackageList: Identifiable {
    let serverId: UUID
    let serverName: String
    var packages: [TAKDataPackageInfo] = []
    /// Why the list is empty when the request failed.
    var notice: String?

    var id: UUID { serverId }
}

@MainActor
final class ServerDataPackageStore: ObservableObject {
    @Published private(set) var lists: [ServerPackageList] = []
    @Published private(set) var isLoading = false
    /// "serverId:hash" of the package being downloaded.
    @Published private(set) var downloading: String?
    @Published private(set) var status: String?

    private static let log = Logger(subsystem: "com.omnitak.mobile", category: "datapackage.server")

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        let servers = MissionSyncManager.shared.enabledServers()
        let results = await withTaskGroup(of: ServerPackageList.self) { group -> [ServerPackageList] in
            for server in servers {
                group.addTask { await ServerDataPackageStore.list(server: server) }
            }
            var out: [ServerPackageList] = []
            for await list in group { out.append(list) }
            return out
        }
        lists = results.sorted { $0.serverName.localizedCaseInsensitiveCompare($1.serverName) == .orderedAscending }
    }

    static func list(server: TAKServer) async -> ServerPackageList {
        var result = ServerPackageList(serverId: server.id, serverName: server.name)
        do {
            let client = TAKRestAPIClient()
            _ = try await client.connect(to: server)
            result.packages = try await client.getDataPackages()
        } catch {
            let (reason, detail) = MissionSyncManager.describe(error)
            result.notice = reason
            log.error("data packages: \(server.name, privacy: .public) failed — \(detail ?? reason, privacy: .public)")
        }
        return result
    }

    func download(_ package: TAKDataPackageInfo, from serverId: UUID, into manager: DataPackageManager) async {
        guard downloading == nil,
              let server = MissionSyncManager.shared.enabledServers().first(where: { $0.id == serverId }) else { return }
        downloading = "\(serverId.uuidString):\(package.hash)"
        status = nil
        defer { downloading = nil }
        do {
            let client = TAKRestAPIClient()
            _ = try await client.connect(to: server)
            let file = try await client.downloadDataPackage(hash: package.hash)
            // The importer names the package after the file, so give it the
            // server's name instead of the hash.
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {
                try? FileManager.default.removeItem(at: folder)
                try? FileManager.default.removeItem(at: file)
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let named = folder.appendingPathComponent(Self.fileName(for: package.name))
            try FileManager.default.copyItem(at: file, to: named)
            _ = try await manager.importPackage(from: named)
            status = "Imported \(package.name)"
        } catch {
            status = "Could not import \(package.name): \(error.localizedDescription)"
            Self.log.error("data packages: import from \(server.name, privacy: .public) failed — \(error.localizedDescription, privacy: .public)")
        }
    }

    /// A safe local file name for a server-supplied package name.
    nonisolated static func fileName(for serverName: String) -> String {
        var base = serverName
            .components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters))
            .joined(separator: "_")
        for ext in [".zip", ".dpkg", ".tak"] where base.lowercased().hasSuffix(ext) {
            base.removeLast(ext.count)
        }
        base = String(base.drop(while: { $0 == "." }).prefix(80))
        return (base.isEmpty ? "package" : base) + ".zip"
    }
}

struct ServerDataPackagesView: View {
    @ObservedObject var packageManager: DataPackageManager
    @StateObject private var store = ServerDataPackageStore()

    private let accent = Color(hex: "#FFFC00")

    var body: some View {
        List {
            if let status = store.status {
                Text(status).font(.system(size: 13)).foregroundColor(accent)
            }
            if store.lists.isEmpty {
                Text(store.isLoading ? "Checking servers…" : "No servers enabled. Enable a TLS TAK server in Servers.")
                    .font(.system(size: 13)).foregroundColor(.secondary)
            }
            ForEach(store.lists) { list in
                Section(list.serverName) {
                    if let notice = list.notice {
                        Text(notice).font(.system(size: 12)).foregroundColor(.orange)
                    } else if list.packages.isEmpty {
                        Text("No data packages").font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    ForEach(list.packages) { package in
                        row(package, serverId: list.serverId)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await store.refresh() }
        .task { await store.refresh() }
    }

    private func row(_ package: TAKDataPackageInfo, serverId: UUID) -> some View {
        HStack {
            Image(systemName: "shippingbox.fill").foregroundColor(accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(package.name).font(.system(size: 14)).lineLimit(1)
                if package.size > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: package.size, countStyle: .file))
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            Spacer()
            if store.downloading == "\(serverId.uuidString):\(package.hash)" {
                ProgressView()
            } else {
                Button {
                    Task { await store.download(package, from: serverId, into: packageManager) }
                } label: {
                    Image(systemName: "arrow.down.circle").font(.system(size: 20))
                }
                .buttonStyle(.borderless)
                .tint(accent)
                .disabled(store.downloading != nil)
                .accessibilityLabel("Download \(package.name)")
            }
        }
    }
}
