//
//  SettingsView.swift
//  OmniTAKMobile
//
//  App settings and preferences
//

import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) var dismiss
    /// How "leaving" this screen works. As a sheet, `dismiss()` closes it —
    /// but as a RootTabView tab nothing is presented, so dismiss() is a
    /// silent no-op and Done was a dead button. The tab context injects
    /// "switch back to the map" here instead.
    var onDone: (() -> Void)? = nil
    @EnvironmentObject private var loc: LocalizationManager
    @AppStorage("userCallsign") private var userCallsign = "ALPHA-1"
    @AppStorage("unitSystem") private var unitSystemString = "Metric"
    @State private var cacheSizeText: String = "—"
    @State private var showCacheCleared = false

    // Issue #57 — custom WMTS/XYZ tile basemap URL (operator-supplied)
    @AppStorage("customTileURL") private var customTileURL = ""
    @State private var customTileURLInput = ""
    @State private var customTileURLError: String? = nil

    // Map Overlay Settings
    @AppStorage("mgrsGridEnabled") private var mgrsGridEnabled = false
    @AppStorage("mgrsGridDensity") private var mgrsGridDensityString = "1km"
    @AppStorage("showMGRSLabels") private var showMGRSLabels = true
    // #178 — on-map staleness overlay. Off by default; read by ATAKMapView.
    @AppStorage("stalenessOverlayEnabled") private var stalenessOverlayEnabled = false
    // #137: hide a teammate not heard from for this many minutes, remove them at
    // twice that. 0 = Never. Read by ContactMaxAgeMonitor and the map.
    @AppStorage(ContactMaxAge.defaultsKey) private var contactMaxAgeMinutes = ContactMaxAge.defaultMinutes
    // #135: Label size: names under markers and the position box, as a whole
    // percent (80 to 160, default 100). Read by ATAKMapView, which redraws at once.
    @AppStorage(LabelSize.storageKey) private var labelScalePercent = LabelSize.defaultPercent
    @AppStorage("coordinateDisplayFormat") private var coordinateFormatString = "MGRS"
    @AppStorage("breadcrumbTrailsEnabled") private var breadcrumbTrailsEnabled = true
    @AppStorage("trailMaxLength") private var trailMaxLength = 100
    @AppStorage("trailColorName") private var trailColorName = "cyan"
    // Self-position marker style — "milstd" = friendly-combat MIL-STD-2525
    // frame (default), "bullseye" = legacy tactical bullseye. Read by the
    // Mapbox puck (TacticalMapView.selfPuckType) and the Cesium self-pip
    // billboard (CesiumMainMap.selfMarkerStyle).
    @AppStorage("selfMarkerStyle") private var selfMarkerStyle = "milstd"
    // #134: hide my own marker on the map. UI only: position reporting is not
    // touched. Read by MapViewController and passed to both engines.
    @AppStorage(SelfMarkerVisibility.defaultsKey)
    private var selfMarkerVisible = SelfMarkerVisibility.defaultVisible
    // Phase 2 of the gy6 plan — toggles the CoreBluetooth FAA Remote ID
    // scanner. Default off because BLE scanning has a battery cost.
    @AppStorage("remoteIdScanEnabled") private var remoteIdScanEnabled = false
    // Phase 3 — the external gyb_detect sensor over BLE GATT. Catches the
    // WiFi-beacon Remote ID the phone can't see and streams it over Bluetooth.
    @AppStorage("gybDetectorEnabled") private var gybDetectorEnabled = false

    @State private var showServersSheet = false
    @State private var showMissionCreationSheet = false
    @State private var showGybSheet = false
    @State private var showProfilesSheet = false

    @ObservedObject private var profileStore = ProfileStore.shared

    var body: some View {
        NavigationView {
            List {
                // User Profile
                Section(loc.t("settings.section.userProfile")) {
                    HStack {
                        Text(loc.t("settings.callsign"))
                        Spacer()
                        TextField(loc.t("settings.callsign"), text: $userCallsign)
                            .multilineTextAlignment(.trailing)
                            .foregroundColor(.blue)
                            .onChange(of: userCallsign) { newValue in
                                // Sync callsign to all services that send CoT
                                PositionBroadcastService.shared.userCallsign = newValue
                                ChatManager.shared.currentUserCallsign = newValue
                            }
                    }
                }

                // Configuration Profiles — above Servers so "scan to join" is the first action
                Section("Configuration Profiles") {
                    Button(action: { showProfilesSheet = true }) {
                        HStack {
                            Image(systemName: "person.3.fill")
                                .foregroundColor(Color(hex: "#FFFC00"))
                                .frame(width: 24)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Manage Profiles")
                                    .foregroundColor(.primary)
                                if let active = profileStore.activeProfile {
                                    Text("Active: \(active.name)")
                                        .font(.system(size: 12))
                                        .foregroundColor(.gray)
                                } else {
                                    Text("Snap & share config via QR")
                                        .font(.system(size: 12))
                                        .foregroundColor(.gray)
                                }
                            }

                            Spacer()

                            Image(systemName: "chevron.right")
                                .font(.system(size: 14))
                                .foregroundColor(.gray)
                        }
                    }
                }

                // Servers (Streamlined)
                Section(loc.t("settings.section.servers")) {
                    Button(action: { showServersSheet = true }) {
                        HStack {
                            // Status indicator
                            Circle()
                                .fill(TAKService.shared.isConnected ? Color(hex: "#00FF00") : Color(hex: "#FF4444"))
                                .frame(width: 10, height: 10)

                            Text(loc.t("settings.manageServers"))
                                .foregroundColor(.primary)

                            Spacer()

                            // Server count/status
                            Text(TAKService.shared.isConnected ? loc.t("settings.connected") : loc.t("settings.servers.count", ServerManager.shared.servers.count))
                                .font(.system(size: 14))
                                .foregroundColor(.gray)

                            Image(systemName: "chevron.right")
                                .font(.system(size: 14))
                                .foregroundColor(.gray)
                        }
                    }
                }

                // Navigation Settings
                Section(loc.t("settings.section.navigation")) {
                    NavigationLink(destination: NavigationSettingsView()) {
                        HStack {
                            Image(systemName: "location.north.line.fill")
                                .foregroundColor(Color(hex: "#FFFC00"))
                                .frame(width: 24)
                            Text(loc.t("settings.routeNavigation"))
                            Spacer()
                            Text(loc.t("settings.atakStyle"))
                                .font(.system(size: 12))
                                .foregroundColor(.gray)
                        }
                    }
                }

                // Customizable bottom toolbar
                Section(loc.t("settings.section.toolbar")) {
                    Button {
                        // Leave settings (back to the map in tab context) so
                        // the toolbar being edited is actually visible.
                        if let onDone { onDone() } else { dismiss() }
                        NotificationCenter.default.post(name: .enterToolbarEditMode, object: nil)
                    } label: {
                        HStack {
                            Image(systemName: "slider.horizontal.3")
                                .foregroundColor(Color(hex: "#FFCC00"))
                                .frame(width: 24)
                            Text(loc.t("settings.customizeToolbar"))
                                .foregroundColor(.primary)
                            Spacer()
                            Text(loc.t("settings.customizeToolbar.hint"))
                                .font(.system(size: 12))
                                .foregroundColor(.gray)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.gray.opacity(0.5))
                        }
                    }
                }


                // Issue #57 — Custom basemap tile URL (WMTS/XYZ)
                Section("Custom Tile Basemap") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("XYZ/WMTS Tile URL")
                            .font(.system(size: 14, weight: .medium))

                        TextField(
                            "https://…/{z}/{x}/{y}.png",
                            text: $customTileURLInput
                        )
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(size: 13, design: .monospaced))
                        .padding(8)
                        .background(Color(.systemGray6))
                        .cornerRadius(6)

                        if let error = customTileURLError {
                            Text(error)
                                .font(.caption2)
                                .foregroundColor(.red)
                        }

                        HStack(spacing: 10) {
                            Button("Apply") {
                                let trimmed = customTileURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    customTileURL = ""
                                    customTileURLError = nil
                                } else if let err = CustomTileURLValidator.validate(
                                    CustomTileURLValidator.normalize(trimmed)
                                ) {
                                    customTileURLError = err
                                } else {
                                    customTileURL = CustomTileURLValidator.normalize(trimmed)
                                    customTileURLError = nil
                                    // Applying activates the layer — the
                                    // operator asked for this basemap, so
                                    // it should be visible on return to
                                    // the map, not parked behind a second
                                    // toggle in the layers panel.
                                    UserDefaults.standard.set(true, forKey: "customTileActive")
                                    NotificationCenter.default.post(
                                        name: .customTileURLDidChange, object: nil
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(hex: "#FFFC00"))
                            .foregroundColor(.black)
                            .font(.system(size: 13, weight: .semibold))

                            if !customTileURL.isEmpty {
                                Button("Clear", role: .destructive) {
                                    customTileURLInput = ""
                                    customTileURL = ""
                                    customTileURLError = nil
                                    UserDefaults.standard.set(false, forKey: "customTileActive")
                                    NotificationCenter.default.post(
                                        name: .customTileURLDidChange, object: nil
                                    )
                                }
                                .font(.system(size: 13))
                            }
                        }

                        if !customTileURL.isEmpty {
                            Text("Active: \(customTileURL)")
                                .font(.caption2)
                                .foregroundColor(.green)
                                .lineLimit(2)
                        }

                        Text("Paste a tile URL with {z}/{x}/{y} placeholders (or ATAK-style {$z}/{$x}/{$y}). Traffic example: https://mt1.google.com/vt/lyrs=m,traffic&x={x}&y={y}&z={z}")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                Section("3D Map (Cesium)") {
                    CesiumIonKeyForm().padding(.vertical, 4)
                }

                // Map Overlay Settings
                Section(loc.t("settings.section.mapOverlays")) {
                    // MGRS Grid Settings. The grid renders on the 2D engine
                    // only — flag that here, and the map auto-switches to 2D
                    // when the grid is enabled while the 3D globe is active.
                    Toggle(loc.t("settings.mgrsGridOverlay"), isOn: $mgrsGridEnabled)

                    Text(loc.t("settings.mgrsGrid.2dOnly"))
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if mgrsGridEnabled {
                        Picker(loc.t("settings.gridDensity"), selection: $mgrsGridDensityString) {
                            Text("100km").tag("100km")
                            Text("10km").tag("10km")
                            Text("1km").tag("1km")
                        }

                        Toggle(loc.t("settings.showGridLabels"), isOn: $showMGRSLabels)
                    }

                    // Coordinate Display Format
                    Picker(loc.t("settings.coordinateFormat"), selection: $coordinateFormatString) {
                        Text(loc.t("settings.coord.dd")).tag("DD")
                        Text(loc.t("settings.coord.dm")).tag("DM")
                        Text(loc.t("settings.coord.dms")).tag("DMS")
                        // MGRS / UTM are bare acronyms — no descriptive
                        // text to translate, left as-is intentionally.
                        Text("MGRS").tag("MGRS")
                        Text("UTM").tag("UTM")
                        Text(loc.t("settings.coord.bng")).tag("BNG")
                        Text(loc.t("settings.coord.twd97")).tag("TWD97")
                    }

                    // Help text for coordinate formats
                    if coordinateFormatString == "BNG" {
                        Text(loc.t("settings.coord.bngHelp"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.top, 4)
                    } else if coordinateFormatString == "TWD97" {
                        Text(loc.t("settings.coord.twd97Help"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.top, 4)
                    }

                    // Self-position marker style — default is the
                    // MIL-STD friendly-combat frame so the operator's
                    // own pip shares iconography with friendly contact
                    // markers. Picking "Bullseye" reverts to the legacy
                    // tactical green disc.
                    Picker(loc.t("settings.selfPositionMarker"), selection: $selfMarkerStyle) {
                        Text(loc.t("settings.marker.milstd")).tag("milstd")
                        Text(loc.t("settings.marker.bullseye")).tag("bullseye")
                        // Issue #66 — heading-indicating arrow puck. Mapbox
                        // rotates the puck via puckBearing = .heading so the
                        // triangle always points in the device's heading direction.
                        Text(loc.t("settings.marker.arrow")).tag("arrow")
                    }

                    // #134: hide my own marker on the map. The style above is kept
                    // for when it is shown again. Android has the same switch (its
                    // "My marker" row in the map layers). Nothing here touches
                    // position reporting.
                    Toggle(loc.t("settings.showMyMarker"), isOn: $selfMarkerVisible)

                    Text(loc.t("settings.showMyMarker.desc"))
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    // #178 — point-age / staleness overlay. Mirrors the Android
                    // "Show point age on map" toggle (same thresholds + copy).
                    Toggle("Show point age on map", isOn: $stalenessOverlayEnabled)

                    Text("Label contact pins with their age and fade them as they go stale " +
                         "(fresh under 1 min, aging 1–5 min, stale over 5 min)")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    // #137: max age for a teammate's marker. Hidden from the map
                    // at this age, listed under "Not heard from" in Contacts, and
                    // removed at twice this age. Same words and choices as Android.
                    Picker(ContactMaxAge.settingTitle, selection: $contactMaxAgeMinutes) {
                        ForEach(ContactMaxAge.choices, id: \.self) { minutes in
                            Text(ContactMaxAge.label(forMinutes: minutes)).tag(minutes)
                        }
                    }
                    .onChange(of: contactMaxAgeMinutes) { _ in
                        ContactMaxAgeMonitor.shared.settingChanged()
                    }

                    Text(ContactMaxAge.settingHelp)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    // #135: Label size. Plain English like "Show point age on map"
                    // above. One stored percent; the map reads it and redraws at once.
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Label size")
                        Picker("Label size", selection: LabelSize.choiceBinding(for: $labelScalePercent)) {
                            ForEach(LabelSize.choices, id: \.self) { percent in
                                Text("\(percent)%").tag(percent)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("Names under markers and the position box on the map. " +
                             "For all other text, use your phone's font size setting.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }

                Section(loc.t("settings.section.droneDetection")) {
                    Toggle(loc.t("settings.faaRemoteIdScanner"), isOn: $remoteIdScanEnabled)

                    Text(loc.t("settings.droneDetection.desc"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.top, 4)

                    if remoteIdScanEnabled {
                        Text(loc.t("settings.droneDetection.permHint"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }

                    // External gyb_detect sensor (WiFi-beacon Remote ID over
                    // BLE GATT) — the phone can't do WiFi RID itself.
                    Toggle(loc.t("settings.gybDetector"), isOn: $gybDetectorEnabled)

                    Text(loc.t("settings.gybDetector.desc"))
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if gybDetectorEnabled {
                        Button {
                            showGybSheet = true
                        } label: {
                            HStack {
                                Label(loc.t("settings.gybConnect"), systemImage: "dot.radiowaves.left.and.right")
                                Spacer()
                                if GybManager.shared.client.isConnected {
                                    Text(loc.t("settings.connected")).font(.caption).foregroundColor(.green)
                                }
                            }
                        }
                    }
                }

                // Language — switches the app UI language live, no
                // restart. Bound straight to LocalizationManager so
                // every observing view re-renders the instant the
                // picker changes.
                Section(loc.t("settings.section.language")) {
                    Picker(
                        loc.t("settings.appLanguage"),
                        selection: Binding(
                            get: { loc.current },
                            set: { loc.setLanguage($0) }
                        )
                    ) {
                        ForEach(LocalizationManager.Language.allCases) { lang in
                            Text("\(lang.flag)  \(lang.displayName)").tag(lang)
                        }
                    }
                }

                // Trail Settings
                Section(loc.t("settings.section.breadcrumbTrails")) {
                    Toggle(loc.t("settings.enableTrails"), isOn: $breadcrumbTrailsEnabled)

                    if breadcrumbTrailsEnabled {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(loc.t("settings.maxTrailLength"))
                                Spacer()
                                Text(loc.t("settings.trailPoints", trailMaxLength))
                                    .foregroundColor(.gray)
                            }
                            Slider(value: Binding(
                                get: { Double(trailMaxLength) },
                                set: { trailMaxLength = Int($0) }
                            ), in: 10...500, step: 10)
                        }

                        Picker(loc.t("settings.trailColor"), selection: $trailColorName) {
                            Text(loc.t("settings.color.cyan")).tag("cyan")
                            Text(loc.t("settings.color.green")).tag("green")
                            Text(loc.t("settings.color.orange")).tag("orange")
                            Text(loc.t("settings.color.red")).tag("red")
                            Text(loc.t("settings.color.blue")).tag("blue")
                        }
                    }
                }

                // Display Settings
                Section(loc.t("settings.section.display")) {
                    // Unit System Picker
                    Picker(loc.t("settings.unitSystem"), selection: $unitSystemString) {
                        Text(loc.t("settings.unit.metric")).tag("Metric")
                        Text(loc.t("settings.unit.imperial")).tag("Imperial")
                    }
                }

                // Performance
                Section(loc.t("settings.section.performance")) {
                    HStack {
                        Text(loc.t("settings.cacheSize"))
                        Spacer()
                        Text(cacheSizeText)
                            .foregroundColor(.gray)
                    }

                    Button(loc.t("settings.clearCache")) {
                        clearCache()
                    }
                    .foregroundColor(.red)
                }

                // Mission — entry point for issue #14 MVP. Sits above Data
                // Management because creating a mission is the prerequisite
                // for the data-package flows that live there.
                Section(loc.t("settings.section.mission")) {
                    Button(action: { showMissionCreationSheet = true }) {
                        HStack {
                            Image(systemName: "flag.checkered")
                                .foregroundColor(Color(hex: "#00BCD4"))
                                .frame(width: 24)
                            Text(loc.t("settings.createMission"))
                                .foregroundColor(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14))
                                .foregroundColor(.gray)
                        }
                    }
                }

                // Data Management
                Section(loc.t("settings.section.dataManagement")) {
                    NavigationLink(destination: DataPackageImportView()) {
                        Text(loc.t("settings.importDataPackage"))
                    }

                    // The app's own log since launch, with export (#169).
                    NavigationLink(destination: DiagnosticsLogView()) {
                        Text("Diagnostics Log")
                    }

                    Button(loc.t("settings.resetToDefaults")) {
                        userCallsign = "ALPHA-1"
                        unitSystemString = "Metric"
                        // Map overlay defaults
                        mgrsGridEnabled = false
                        mgrsGridDensityString = "1km"
                        showMGRSLabels = true
                        coordinateFormatString = "MGRS"
                        breadcrumbTrailsEnabled = true
                        trailMaxLength = 100
                        trailColorName = "cyan"
                    }
                    .foregroundColor(.orange)
                }

                // Danger Zone
                Section(loc.t("settings.section.dangerZone")) {
                    Button(loc.t("settings.clearAllTeamData")) {
                        TeamService.shared.clearAllTeamData()
                    }
                    .foregroundColor(.red)
                }
            }
            .navigationTitle(loc.t("settings.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(loc.t("settings.done")) {
                        if let onDone { onDone() } else { dismiss() }
                    }
                }
            }
            .sheet(isPresented: $showProfilesSheet) {
                ProfilesView()
                    .environmentObject(loc)
            }
            .sheet(isPresented: $showServersSheet) {
                ServersView()
            }
            .sheet(isPresented: $showMissionCreationSheet) {
                MissionCreationSheet()
            }
            .sheet(isPresented: $showGybSheet) {
                GybDetectorView()
            }
            .onChange(of: gybDetectorEnabled) { newValue in
                GybManager.shared.setEnabled(newValue)
            }
            .alert(loc.t("settings.cacheCleared.title"), isPresented: $showCacheCleared) {
                Button(loc.t("settings.ok"), role: .cancel) {}
            }
            .onAppear {
                refreshCacheSize()
                // Populate the text field from the persisted URL on open.
                customTileURLInput = customTileURL
            }
        }
    }

    private func refreshCacheSize() {
        // Sizing the tile cache walks every file on disk — for a user with a
        // large offline map cache that's thousands of files and can block for
        // hundreds of ms to seconds. Doing it in onAppear on the main thread
        // is what made Settings open laggy/janky (scales with cache size, so
        // it's intermittent across users). Compute off-main, publish back.
        DispatchQueue.global(qos: .utility).async {
            let urlBytes = URLCache.shared.currentDiskUsage + URLCache.shared.currentMemoryUsage
            let total = Int64(urlBytes) + tileCacheSizeBytes()
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useMB, .useGB, .useKB]
            formatter.countStyle = .file
            let text = formatter.string(fromByteCount: total)
            DispatchQueue.main.async { cacheSizeText = text }
        }
    }

    private func tileCacheSizeBytes() -> Int64 {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return 0
        }
        let tileDir = cachesDir.appendingPathComponent("tiles", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: tileDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    private func clearCache() {
        URLCache.shared.removeAllCachedResponses()
        if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let tileDir = cachesDir.appendingPathComponent("tiles", isDirectory: true)
            try? FileManager.default.removeItem(at: tileDir)
        }
        refreshCacheSize()
        showCacheCleared = true
    }
}
