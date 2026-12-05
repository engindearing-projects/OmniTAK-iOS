//
//  PointDropperService.swift
//  OmniTAKMobile
//
//  Service for managing point markers, CRUD operations, and CoT broadcasting
//

import Foundation
import Combine
import CoreLocation
import MapKit

// MARK: - Point Dropper Service

/// Centralized service for point marker operations
class PointDropperService: ObservableObject {
    // Published properties
    @Published var markers: [PointMarker] = []
    @Published var selectedMarker: PointMarker?
    @Published var dropperState: PointDropperState = .idle
    @Published var currentAffiliation: MarkerAffiliation = .hostile
    @Published var recentMarkers: [PointMarker] = []

    // TAK Service reference for broadcasting
    private weak var takService: TAKService?

    /// Nothing in the app ever called `configure(takService:)`, so the reference stayed nil and every
    /// broadcast stopped at "TAKService not configured for broadcasting": the Point Drop tool's switch,
    /// the antenna buttons, and the share over the mesh that follows the server send. Fall back to the
    /// app-wide TAK service.
    private var effectiveTAKService: TAKService { takService ?? TAKService.shared }

    // Persistence
    private let persistence: PointMarkerPersistence
    private var cancellables = Set<AnyCancellable>()

    // Events
    var onEvent: ((PointDropperEvent) -> Void)?

    // Configuration
    var maxRecentMarkers: Int = 10
    var defaultStaleTime: TimeInterval = 3600  // 1 hour

    // Singleton instance
    static let shared = PointDropperService()

    init(persistence: PointMarkerPersistence = PointMarkerPersistence()) {
        self.persistence = persistence
        loadAllMarkers()
    }

    // MARK: - Configuration

    func configure(takService: TAKService) {
        self.takService = takService
    }

    // MARK: - Marker CRUD Operations

    /// Create a new point marker.
    ///
    /// A new marker is never marked as sent (`isBroadcast`, the list's "SENT"): `broadcastMarker`
    /// marks it once a server has taken it, so a marker dropped with no server connected does not
    /// claim it reached the team. The same goes for every quick drop below.
    @discardableResult
    func createMarker(
        name: String,
        affiliation: MarkerAffiliation,
        coordinate: CLLocationCoordinate2D,
        altitude: Double? = nil,
        remarks: String? = nil,
        saluteReport: SALUTEReport? = nil,
        createdBy: String? = nil,
        broadcast: Bool = false
    ) -> PointMarker {
        let marker = PointMarker(
            name: name,
            affiliation: affiliation,
            coordinate: coordinate,
            altitude: altitude,
            remarks: remarks,
            saluteReport: saluteReport,
            createdBy: createdBy,
            isBroadcast: false
        )

        markers.append(marker)
        updateRecentMarkers(marker)
        saveMarkers()

        #if DEBUG
        print("📍 Created \(affiliation.displayName) marker: \(name) at (\(coordinate.latitude), \(coordinate.longitude))")
        #endif

        // Broadcast if requested
        if broadcast {
            broadcastMarker(marker)
        }

        onEvent?(.markerCreated(marker))
        return marker
    }

    /// Quick drop marker at location with current affiliation
    @discardableResult
    func quickDrop(at coordinate: CLLocationCoordinate2D, name: String? = nil, broadcast: Bool = false) -> PointMarker {
        let markerName = name ?? generateMarkerName(for: currentAffiliation)
        return createMarker(
            name: markerName,
            affiliation: currentAffiliation,
            coordinate: coordinate,
            broadcast: broadcast
        )
    }

    /// A marker the operator drops from the map: the radial menu, the Drop Pin button, the cursor and
    /// the bar's Drop Pin shortcut. It is the kind they picked, and it goes to the team at once, as a
    /// drop from the Point Drop tool does (that tool's switch starts on).
    ///
    /// The kind is set first because the marker's name, CoT type and icon all come from
    /// `currentAffiliation`, which starts on Hostile. Dropped without it, a Friendly pin was a Hostile
    /// marker with a friendly name, and sent, it would have gone to the team as Hostile.
    @discardableResult
    func dropShared(affiliation: MarkerAffiliation, at coordinate: CLLocationCoordinate2D, name: String? = nil) -> PointMarker {
        currentAffiliation = affiliation
        let marker = quickDrop(at: coordinate, name: name, broadcast: true)
        return getMarker(id: marker.id) ?? marker
    }

    /// Quick drop a FEMA / IC marker at location. Issue #13 MVP — see
    /// `FemaIconSet.swift` for the SF-Symbols-vs-real-FEMA stand-in note.
    @discardableResult
    func quickDropFema(
        _ icon: FemaIcon,
        at coordinate: CLLocationCoordinate2D,
        name: String? = nil,
        broadcast: Bool = false
    ) -> PointMarker {
        // FEMA icons aren't friendly/hostile by themselves; default to neutral
        // affiliation so downstream code that still looks at .affiliation has
        // something sensible. The femaIcon override drives rendering + CoT.
        let markerName = name ?? generateFemaMarkerName(for: icon)
        let marker = PointMarker(
            name: markerName,
            affiliation: .neutral,
            coordinate: coordinate,
            femaIcon: icon,
            isBroadcast: false
        )

        markers.append(marker)
        updateRecentMarkers(marker)
        saveMarkers()

        #if DEBUG
        print("📍 FEMA quick drop: \(icon.displayName) at (\(coordinate.latitude), \(coordinate.longitude))")
        #endif

        if broadcast {
            broadcastMarker(marker)
        }

        onEvent?(.markerCreated(marker))
        return marker
    }

    private func generateFemaMarkerName(for icon: FemaIcon) -> String {
        let count = markers.filter { $0.femaIcon == icon }.count + 1
        let f = DateFormatter()
        f.dateFormat = "HHmm"
        return "\(icon.shortCode)-\(count)-\(f.string(from: Date()))"
    }

    /// Quick drop a standard TAK Spot Map marker (issue #75). The chosen color
    /// drives the dot, the canonical `b-m-p-s-m` CoT type, and the
    /// `COT_MAPPING_SPOTMAP/{color}` usericon path so it round-trips with ATAK.
    @discardableResult
    func quickDropTAK(
        _ icon: TAKSpotIcon,
        at coordinate: CLLocationCoordinate2D,
        name: String? = nil,
        broadcast: Bool = false
    ) -> PointMarker {
        // Spot-map points are affiliation-agnostic; default to unknown so any
        // code still reading `.affiliation` has a sane value. The takIcon
        // override drives rendering + CoT type/color.
        let markerName = name ?? generateTAKMarkerName(for: icon)
        let marker = PointMarker(
            name: markerName,
            affiliation: .unknown,
            coordinate: coordinate,
            takIcon: icon,
            isBroadcast: false
        )

        markers.append(marker)
        updateRecentMarkers(marker)
        saveMarkers()

        #if DEBUG
        print("📍 TAK spot drop: \(icon.displayName) at (\(coordinate.latitude), \(coordinate.longitude))")
        #endif

        if broadcast {
            broadcastMarker(marker)
        }

        onEvent?(.markerCreated(marker))
        return marker
    }

    private func generateTAKMarkerName(for icon: TAKSpotIcon) -> String {
        let count = markers.filter { $0.takIcon == icon }.count + 1
        let f = DateFormatter()
        f.dateFormat = "HHmm"
        return "SPOT-\(icon.displayName.uppercased())-\(count)-\(f.string(from: Date()))"
    }

    /// Quick drop a standard TAK Markers (2525C) marker (issue #75). Renders
    /// MIL-STD-2525 symbology and emits the `COT_MAPPING_2525C/{type}` path so
    /// it round-trips with ATAK / iTAK.
    @discardableResult
    func quickDropTAKMarkers(
        _ icon: TAKMarkersIcon,
        at coordinate: CLLocationCoordinate2D,
        name: String? = nil,
        broadcast: Bool = false
    ) -> PointMarker {
        // Carry a sensible affiliation parsed from the 2525 type so any code
        // still reading `.affiliation` (counts, color) stays consistent; the
        // markersIcon override drives rendering + CoT type/path.
        let affiliation = MarkerCoTGenerator.parseAffiliation(from: icon.cotType)
        let markerName = name ?? generateTAKMarkersName(for: icon)
        let marker = PointMarker(
            name: markerName,
            affiliation: affiliation,
            coordinate: coordinate,
            markersIcon: icon,
            isBroadcast: false
        )

        markers.append(marker)
        updateRecentMarkers(marker)
        saveMarkers()

        #if DEBUG
        print("📍 TAK markers drop: \(icon.displayName) at (\(coordinate.latitude), \(coordinate.longitude))")
        #endif

        if broadcast { broadcastMarker(marker) }
        onEvent?(.markerCreated(marker))
        return marker
    }

    private func generateTAKMarkersName(for icon: TAKMarkersIcon) -> String {
        let count = markers.filter { $0.markersIcon == icon }.count + 1
        let f = DateFormatter()
        f.dateFormat = "HHmm"
        return "\(icon.shortName)-\(count)-\(f.string(from: Date()))"
    }

    /// Quick drop a standard TAK Google place marker (issue #75). Renders a
    /// place pin and emits the `{googleUID}/{token}.png` path so it round-trips
    /// with ATAK / iTAK.
    @discardableResult
    func quickDropTAKGoogle(
        _ icon: TAKGoogleIcon,
        at coordinate: CLLocationCoordinate2D,
        name: String? = nil,
        broadcast: Bool = false
    ) -> PointMarker {
        // Google pack markers are affiliation-agnostic (ATAK files them under
        // unknown); default to unknown so any `.affiliation` reader is sane.
        let markerName = name ?? generateTAKGoogleName(for: icon)
        let marker = PointMarker(
            name: markerName,
            affiliation: .unknown,
            coordinate: coordinate,
            googleIcon: icon,
            isBroadcast: false
        )

        markers.append(marker)
        updateRecentMarkers(marker)
        saveMarkers()

        #if DEBUG
        print("📍 TAK google drop: \(icon.displayName) at (\(coordinate.latitude), \(coordinate.longitude))")
        #endif

        if broadcast { broadcastMarker(marker) }
        onEvent?(.markerCreated(marker))
        return marker
    }

    private func generateTAKGoogleName(for icon: TAKGoogleIcon) -> String {
        let count = markers.filter { $0.googleIcon == icon }.count + 1
        let f = DateFormatter()
        f.dateFormat = "HHmm"
        return "\(icon.displayName.uppercased())-\(count)-\(f.string(from: Date()))"
    }

    /// Quick drop a marker from an imported ATAK iconset pack (issue #75 Phase 2).
    /// The `iconsetPath` is the canonical ATAK wire format:
    /// `"<pack-uid>/<filename-without-extension>"`.
    @discardableResult
    func quickDropImported(
        iconsetPath: String,
        iconName: String,
        at coordinate: CLLocationCoordinate2D,
        name: String? = nil,
        broadcast: Bool = false
    ) -> PointMarker {
        let markerName = name ?? generateImportedIconName(iconName: iconName)
        let marker = PointMarker(
            name: markerName,
            affiliation: .unknown,
            coordinate: coordinate,
            importedIconsetPath: iconsetPath,
            isBroadcast: false
        )
        markers.append(marker)
        updateRecentMarkers(marker)
        saveMarkers()
        if broadcast { broadcastMarker(marker) }
        onEvent?(.markerCreated(marker))
        return marker
    }

    private func generateImportedIconName(iconName: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "HHmm"
        return "\(iconName.uppercased())-\(f.string(from: Date()))"
    }

    /// Get marker by ID
    func getMarker(id: UUID) -> PointMarker? {
        return markers.first { $0.id == id }
    }

    /// Get marker by UID
    func getMarker(uid: String) -> PointMarker? {
        return markers.first { $0.uid == uid }
    }

    /// Update an existing marker
    func updateMarker(_ marker: PointMarker) {
        if let index = markers.firstIndex(where: { $0.id == marker.id }) {
            var updatedMarker = marker
            updatedMarker.touch()
            markers[index] = updatedMarker
            updateRecentMarkers(updatedMarker)
            saveMarkers()

            #if DEBUG
            print("✏️ Updated marker: \(marker.name)")
            #endif
            onEvent?(.markerUpdated(updatedMarker))
        }
    }

    /// Save an edit from the Edit Marker sheet. `share` is the sheet's "Broadcast to TAK Server" switch.
    ///
    /// With the switch on, the edited marker is sent, again if it was sent before, so teammates have
    /// the edit under the same uid. The switch used to set the marker's flag and send nothing. The
    /// SENT mark stays only while a server has taken the marker: switching on with no server
    /// connected leaves it unsent, and switching off clears it.
    func saveEdit(_ marker: PointMarker, share: Bool) {
        var edited = marker
        edited.isBroadcast = share && marker.isBroadcast
        updateMarker(edited)
        if share { broadcastMarker(edited) }
    }

    /// Delete a marker
    func deleteMarker(_ marker: PointMarker) {
        // Clear selected marker if it's the one being deleted
        if selectedMarker?.id == marker.id {
            selectedMarker = nil
            dropperState = .idle
        }

        markers.removeAll { $0.id == marker.id }
        recentMarkers.removeAll { $0.id == marker.id }
        saveMarkers()

        #if DEBUG
        print("🗑️ Deleted marker: \(marker.name)")
        #endif
        onEvent?(.markerDeleted(marker))
    }

    /// Delete marker by ID
    func deleteMarker(id: UUID) {
        if let marker = getMarker(id: id) {
            deleteMarker(marker)
        }
    }

    /// Delete all markers
    func deleteAllMarkers() {
        // Clear selected marker
        selectedMarker = nil
        dropperState = .idle

        markers.removeAll()
        recentMarkers.removeAll()
        saveMarkers()
        #if DEBUG
        print("🗑️ Deleted all markers")
        #endif
    }

    /// Delete markers by affiliation
    func deleteMarkers(affiliation: MarkerAffiliation) {
        // Clear selected marker if it matches the affiliation being deleted
        if let selected = selectedMarker, selected.affiliation == affiliation {
            selectedMarker = nil
            dropperState = .idle
        }

        let count = markers.filter { $0.affiliation == affiliation }.count
        markers.removeAll { $0.affiliation == affiliation }
        recentMarkers.removeAll { $0.affiliation == affiliation }
        saveMarkers()
        #if DEBUG
        print("🗑️ Deleted \(count) \(affiliation.displayName) markers")
        #endif
    }

    // MARK: - SALUTE Report

    /// Add or update SALUTE report for a marker
    func setSALUTEReport(_ report: SALUTEReport, for markerId: UUID) {
        if let index = markers.firstIndex(where: { $0.id == markerId }) {
            markers[index].saluteReport = report
            markers[index].touch()
            saveMarkers()

            let marker = markers[index]
            print("📋 Added SALUTE report to marker: \(marker.name)")
            onEvent?(.saluteReportGenerated(marker))
        }
    }

    /// Generate SALUTE report text for a marker
    func generateSALUTEReportText(for marker: PointMarker) -> String {
        guard let report = marker.saluteReport else {
            return "No SALUTE report available"
        }
        return report.formattedReport
    }

    // MARK: - Broadcasting

    /// Broadcast a marker as CoT message
    func broadcastMarker(_ marker: PointMarker) {
        let xml = MarkerCoTGenerator.generateCoT(for: marker, staleTime: defaultStaleTime)
        let sentToServer = effectiveTAKService.sendCoT(xml: xml)

        // Also push the marker over the mesh so it reaches off-grid peers on
        // Meshtastic PortNum 78 (TAKPacketV2). This is independent of the TAK
        // server send — a marker should reach the mesh even when no server is
        // connected. Fire-and-forget on the main actor (the manager is
        // @MainActor and applies its own per-uid throttle + hop limit), the
        // same pattern ChatManager / PositionBroadcastService use.
        let event = MarkerCoTGenerator.cotEvent(for: marker, staleTime: defaultStaleTime)
        Task { @MainActor in
            if MeshtasticManager.shared.isConnected {
                MeshtasticManager.shared.sendCoTOverMesh(event)
            }
        }

        if sentToServer {
            // Update marker to mark as broadcast
            if let index = markers.firstIndex(where: { $0.id == marker.id }) {
                markers[index].isBroadcast = true
                markers[index].touch()
                saveMarkers()

                // The recent markers hold copies of the markers, and their cards say BROADCAST from
                // their own copy, so the copy is brought up to date too.
                if let recent = recentMarkers.firstIndex(where: { $0.id == marker.id }) {
                    recentMarkers[recent] = markers[index]
                }
            }

            #if DEBUG
            print("📤 Broadcast marker: \(marker.name)")
            #endif
            onEvent?(.markerBroadcast(marker))
        } else {
            print("❌ Failed to broadcast marker: \(marker.name)")
        }
    }

    /// Broadcast all markers
    func broadcastAllMarkers() {
        for marker in markers {
            broadcastMarker(marker)
        }
    }

    /// Broadcast markers by affiliation
    func broadcastMarkers(affiliation: MarkerAffiliation) {
        let filteredMarkers = markers.filter { $0.affiliation == affiliation }
        for marker in filteredMarkers {
            broadcastMarker(marker)
        }
    }

    // MARK: - Filtering and Sorting

    /// Get markers by affiliation
    func markers(for affiliation: MarkerAffiliation) -> [PointMarker] {
        return markers.filter { $0.affiliation == affiliation }
    }

    /// Get markers sorted by timestamp (newest first)
    func markersSortedByTime() -> [PointMarker] {
        return markers.sorted { $0.timestamp > $1.timestamp }
    }

    /// Get markers sorted by distance from a location
    func markersSortedByDistance(from location: CLLocation) -> [PointMarker] {
        return markers.sorted { marker1, marker2 in
            let loc1 = CLLocation(latitude: marker1.coordinate.latitude,
                                longitude: marker1.coordinate.longitude)
            let loc2 = CLLocation(latitude: marker2.coordinate.latitude,
                                longitude: marker2.coordinate.longitude)

            return location.distance(from: loc1) < location.distance(from: loc2)
        }
    }

    /// Get markers within a radius
    func markersNear(location: CLLocation, radius: CLLocationDistance) -> [PointMarker] {
        return markers.filter { marker in
            let markerLocation = CLLocation(
                latitude: marker.coordinate.latitude,
                longitude: marker.coordinate.longitude
            )
            return location.distance(from: markerLocation) <= radius
        }
    }

    /// Search markers by name
    func searchMarkers(query: String) -> [PointMarker] {
        guard !query.isEmpty else { return markers }

        return markers.filter { marker in
            marker.name.localizedCaseInsensitiveContains(query) ||
            (marker.remarks?.localizedCaseInsensitiveContains(query) ?? false) ||
            marker.affiliation.displayName.localizedCaseInsensitiveContains(query)
        }
    }

    // MARK: - Map Annotations

    /// Get all marker annotations for map display
    func getAllAnnotations() -> [PointMarkerAnnotation] {
        return markers.map { $0.createAnnotation() }
    }

    /// Get annotations filtered by affiliation
    func getAnnotations(for affiliation: MarkerAffiliation) -> [PointMarkerAnnotation] {
        return markers
            .filter { $0.affiliation == affiliation }
            .map { $0.createAnnotation() }
    }

    /// Get MKOverlay for marker (circle indicator)
    func getOverlay(for marker: PointMarker, radius: CLLocationDistance = 50) -> MKCircle {
        return MKCircle(center: marker.coordinate, radius: radius)
    }

    // MARK: - State Management

    func startDropping(affiliation: MarkerAffiliation) {
        currentAffiliation = affiliation
        dropperState = .placing
        #if DEBUG
        print("🎯 Point dropper active: \(affiliation.displayName)")
        #endif
    }

    func cancelDropping() {
        dropperState = .idle
        print("❌ Point dropper cancelled")
    }

    func selectMarker(_ marker: PointMarker) {
        selectedMarker = marker
        dropperState = .editing(marker)
    }

    func deselectMarker() {
        selectedMarker = nil
        dropperState = .idle
    }

    // MARK: - Helper Methods

    private func generateMarkerName(for affiliation: MarkerAffiliation) -> String {
        let count = markers.filter { $0.affiliation == affiliation }.count + 1
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "HHmm"
        let timeStr = dateFormatter.string(from: Date())

        return "\(affiliation.shortCode)-\(count)-\(timeStr)"
    }

    private func updateRecentMarkers(_ marker: PointMarker) {
        // Remove if already exists
        recentMarkers.removeAll { $0.id == marker.id }

        // Add to front
        recentMarkers.insert(marker, at: 0)

        // Trim to max
        if recentMarkers.count > maxRecentMarkers {
            recentMarkers = Array(recentMarkers.prefix(maxRecentMarkers))
        }
    }

    // MARK: - Persistence

    private func loadAllMarkers() {
        markers = persistence.loadMarkers()
        #if DEBUG
        print("📂 Loaded \(markers.count) point markers")
        #endif

        // Populate recent markers from loaded data
        recentMarkers = Array(markersSortedByTime().prefix(maxRecentMarkers))
    }

    private func saveMarkers() {
        persistence.saveMarkers(markers)
    }

    // MARK: - Statistics

    var markerCount: Int {
        markers.count
    }

    var hostileCount: Int {
        markers.filter { $0.affiliation == .hostile }.count
    }

    var friendlyCount: Int {
        markers.filter { $0.affiliation == .friendly }.count
    }

    var unknownCount: Int {
        markers.filter { $0.affiliation == .unknown }.count
    }

    var neutralCount: Int {
        markers.filter { $0.affiliation == .neutral }.count
    }

    func markerCountByAffiliation() -> [MarkerAffiliation: Int] {
        var counts: [MarkerAffiliation: Int] = [:]
        for affiliation in MarkerAffiliation.allCases {
            counts[affiliation] = markers.filter { $0.affiliation == affiliation }.count
        }
        return counts
    }

    var broadcastedCount: Int {
        markers.filter { $0.isBroadcast }.count
    }

    var withSALUTECount: Int {
        markers.filter { $0.saluteReport != nil }.count
    }
}

// MARK: - Point Marker Persistence

/// Handles saving and loading point markers using UserDefaults
class PointMarkerPersistence {
    private let userDefaults = UserDefaults.standard
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private let markersKey = "PointDropperService.markers"

    // MARK: - Markers

    func saveMarkers(_ markers: [PointMarker]) {
        do {
            let data = try encoder.encode(markers)
            userDefaults.set(data, forKey: markersKey)
            #if DEBUG
            print("💾 Saved \(markers.count) point markers to UserDefaults")
            #endif
        } catch {
            print("❌ Failed to save point markers: \(error)")
        }
    }

    func loadMarkers() -> [PointMarker] {
        guard let data = userDefaults.data(forKey: markersKey) else {
            return []
        }

        do {
            let markers = try decoder.decode([PointMarker].self, from: data)
            return markers
        } catch {
            print("❌ Failed to load point markers: \(error)")
            return []
        }
    }

    // MARK: - Clear All

    func clearAll() {
        userDefaults.removeObject(forKey: markersKey)
        #if DEBUG
        print("🗑️ Cleared all point marker data from UserDefaults")
        #endif
    }
}
