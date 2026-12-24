//
//  CesiumIonKey.swift
//  OmniTAKMobile
//
//  The 3D globe streams its imagery and terrain from Cesium ion, which needs
//  an access token. The app ships without one: each operator adds a token from
//  their own (free) Cesium ion account. It is kept in the keychain.
//

import SwiftUI
import Security

// MARK: - Storage

protocol CesiumIonKeyStoring {
    func read() -> String?
    /// Stores the key, or removes it when nil. False when the store refused.
    func write(_ key: String?) -> Bool
}

struct KeychainCesiumIonKeyStore: CesiumIonKeyStoring {
    private let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.omnitak.mobile.cesium-ion",
        kSecAttrAccount as String: "access-token"
    ]

    func read() -> String? {
        var query = item
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ key: String?) -> Bool {
        guard let key else {
            let status = SecItemDelete(item as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let values: [String: Any] = [kSecValueData as String: Data(key.utf8),
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        let updated = SecItemUpdate(item as CFDictionary, values as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }
        return SecItemAdd(item.merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }
}

// MARK: - The operator's key

final class CesiumIonKey: ObservableObject {
    static let shared = CesiumIonKey()

    enum Problem: LocalizedError, Equatable {
        case malformed, refused, notStored

        var errorDescription: String? {
            switch self {
            case .malformed: return "That does not look like a Cesium ion access token. Copy the whole token."
            case .refused: return "Cesium ion did not accept this token. Check that it was copied whole and has not been deleted."
            case .notStored: return "The token could not be saved on this device."
            }
        }
    }

    static let tokensPage = URL(string: "https://ion.cesium.com/tokens")!

    /// Empty when the operator has not added one.
    @Published private(set) var value: String
    var isSet: Bool { !value.isEmpty }

    private let store: CesiumIonKeyStoring
    private let isRefused: (String) async -> Bool

    init(store: CesiumIonKeyStoring = KeychainCesiumIonKeyStore(),
         isRefused: @escaping (String) async -> Bool = CesiumIonKey.cesiumRefuses) {
        self.store = store
        self.isRefused = isRefused
        value = store.read().flatMap(Self.normalized) ?? ""
    }

    /// The token without surrounding space, or nil when it cannot be one. The
    /// token is written into the globe's page, so only token characters pass.
    static func normalized(_ text: String) -> String? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        return key.count >= 20 && allowed ? key : nil
    }

    @MainActor
    func save(_ text: String) async throws {
        guard let key = Self.normalized(text) else { throw Problem.malformed }
        if await isRefused(key) { throw Problem.refused }
        guard store.write(key) else { throw Problem.notStored }
        value = key
    }

    @MainActor
    func remove() throws {
        guard store.write(nil) else { throw Problem.notStored }
        value = ""
    }

    /// True only when Cesium says the token is invalid. Offline, or on any
    /// other answer, the token is kept: it may well be good.
    static func cesiumRefuses(_ key: String) async -> Bool {
        var request = URLRequest(url: URL(string: "https://api.cesium.com/v1/assets/2/endpoint")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 401
    }
}

// MARK: - Views

/// The token field with its buttons, used in Settings and on the 3D map.
struct CesiumIonKeyForm: View {
    @ObservedObject private var key = CesiumIonKey.shared
    @State private var input = ""
    @State private var problem: String?
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("The 3D globe needs your own Cesium ion access token. A free Cesium ion account includes one.")
                .font(.caption)
                .foregroundColor(.secondary)
            Link("Get a token at ion.cesium.com", destination: CesiumIonKey.tokensPage)
                .font(.system(size: 13))

            if key.isSet {
                Label("Token saved on this device", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.green)
            }

            SecureField(key.isSet ? "Paste a new token" : "Paste your token", text: $input)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .padding(8)
                .background(Color(.systemGray6))
                .cornerRadius(6)

            if let problem {
                Text(problem).font(.caption2).foregroundColor(.red)
            }

            HStack(spacing: 12) {
                Button(isSaving ? "Checking…" : "Save token", action: save)
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#FFFC00"))
                    .foregroundColor(.black)
                    .disabled(isSaving || input.isEmpty)
                if key.isSet {
                    Button("Remove", role: .destructive, action: remove)
                        .buttonStyle(.borderless)
                }
            }
            .font(.system(size: 13, weight: .semibold))
        }
    }

    private func save() {
        isSaving = true
        problem = nil
        Task {
            do {
                try await key.save(input)
                input = ""
            } catch {
                problem = error.localizedDescription
            }
            isSaving = false
        }
    }

    private func remove() {
        do {
            try key.remove()
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// Stands in for the globe until the operator has added a token. The form is
/// in a sheet: the keyboard would push the map's toolbars over it here.
struct CesiumIonKeyRequiredView: View {
    let onUse2D: () -> Void
    @State private var showForm = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                Label("3D map", systemImage: "globe.americas.fill")
                    .font(.headline)
                Text("The 3D globe needs your own Cesium ion access token.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Button("Add token") { showForm = true }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#FFFC00"))
                    .foregroundColor(.black)
                Button("Use the 2D map", action: onUse2D)
            }
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 40)
        }
        .environment(\.colorScheme, .dark)
        .sheet(isPresented: $showForm) {
            NavigationView {
                Form { CesiumIonKeyForm().padding(.vertical, 4) }
                    .navigationTitle("3D Map (Cesium)")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showForm = false }
                        }
                    }
            }
        }
    }
}
