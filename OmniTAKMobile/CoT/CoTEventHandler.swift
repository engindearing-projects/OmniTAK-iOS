//
//  CoTEventHandler.swift
//  OmniTAKMobile
//
//  Route parsed CoT events to appropriate handlers and publish updates via Combine
//

import Foundation
import Combine
import CoreLocation
import UserNotifications

// MARK: - CoT Event Handler

class CoTEventHandler: ObservableObject {
    static let shared = CoTEventHandler()

    // MARK: - Published Properties

    @Published var latestPositionUpdate: CoTEvent?
    @Published var latestChatMessage: ChatMessage?
    @Published var activeEmergencies: [EmergencyAlert] = []
    @Published var receivedEventCount: Int = 0
    @Published var lastEventTime: Date?

    // MARK: - Event Publishers

    let positionUpdatePublisher = PassthroughSubject<CoTEvent, Never>()
    let chatMessagePublisher = PassthroughSubject<ChatMessage, Never>()
    let emergencyAlertPublisher = PassthroughSubject<EmergencyAlert, Never>()
    let waypointPublisher = PassthroughSubject<CoTEvent, Never>()
    let unknownEventPublisher = PassthroughSubject<String, Never>()

    // MARK: - Notification Names

    static let positionUpdateNotification = Notification.Name("CoTPositionUpdate")
    static let chatMessageNotification = Notification.Name("CoTChatMessage")
    static let emergencyAlertNotification = Notification.Name("CoTEmergencyAlert")
    static let waypointNotification = Notification.Name("CoTWaypoint")

    // MARK: - Dependencies

    private weak var takService: TAKService?
    private weak var chatManager: ChatManager?
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Configuration

    var enableNotifications: Bool = true
    var enableEmergencyAlerts: Bool = true

    /// How long to keep events before considering them stale (default: 1 hour)
    var staleEventThreshold: TimeInterval = 3600

    private var staleCleanupTimer: Timer?

    private let notifications: NotificationCentering

    /// When the latest copy of each active alert arrived, by alert uid.
    private var emergencyLastSeen: [String: Date] = [:]

    /// A copy of an alert that comes after this many seconds of silence for its uid is a new alert,
    /// not another copy of the one before. A TAK Server repeats an alert every few seconds and a phone
    /// every 30 s, so a gap this long means the alert ended and its cancel was missed (the phone was
    /// offline), and the same operator may be raising another.
    static let emergencySilenceLimit: TimeInterval = 300

    /// The time of day. A test sets it.
    var clock: () -> Date = Date.init

    private init() {
        notifications = SystemNotificationCenter()
        // No permission question here: it used to be put on top of the Welcome page at launch.
        // It is asked when the first notification is about to be shown (see `deliver`).
        startStaleEventCleanup()
    }

    /// For a test: a handler that shows its notifications through `notifications`.
    init(notifications: NotificationCentering) {
        self.notifications = notifications
        startStaleEventCleanup()
    }

    /// Start periodic cleanup of stale events
    private func startStaleEventCleanup() {
        // Run cleanup every 5 minutes
        staleCleanupTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.cleanupStaleEvents()
        }
    }

    /// Remove events older than staleEventThreshold
    private func cleanupStaleEvents() {
        guard let service = takService else { return }

        let cutoffDate = Date().addingTimeInterval(-staleEventThreshold)
        let originalCount = service.cotEvents.count
        let maxAgeMinutes = ContactMaxAge.currentMinutes()
        let selfUID = PositionBroadcastService.shared.userUID

        service.cotEvents.removeAll { event in
            // Exempt locally-dropped / shared tactical point markers
            // (uid "marker-…") from the stale sweep. A marker a teammate shared
            // (or one we dropped) is a deliberate, persistent annotation — it
            // must not ghost-expire just because no fresh position update for it
            // arrives within the stale window the way a live EUD's PPLI does.
            // Markers are removed explicitly via removeEvent(uid:) instead.
            //
            // #137: while the contact max age is on, the contacts it governs
            // (other operators' own position reports) are left to it, so a max
            // age of 1 h or 2 h is not cut short by this hour. With Never this is
            // unchanged. The rule is in ContactMaxAge.hourlySweepRemoves.
            // #219: a subscribed mission's items are not live reports.
            if !event.missions.isEmpty { return false }
            return ContactMaxAge.hourlySweepRemoves(
                event, cutoff: cutoffDate, maxAgeMinutes: maxAgeMinutes, selfUID: selfUID
            )
        }

        let removedCount = originalCount - service.cotEvents.count
        if removedCount > 0 {
            #if DEBUG
            print("🧹 CoTEventHandler: Cleaned up \(removedCount) stale events (older than \(Int(staleEventThreshold/60)) minutes)")
            #endif
        }
    }

    /// Remove a single tracked contact by UID (e.g. a stale Remote ID / gyb
    /// drone) so the map drops its marker immediately rather than waiting for
    /// the staleEventThreshold backstop.
    func removeEvent(uid: String) {
        guard let service = takService else { return }
        service.cotEvents.removeAll { $0.uid == uid }
    }

    // MARK: - Setup

    func configure(takService: TAKService, chatManager: ChatManager) {
        self.takService = takService
        self.chatManager = chatManager

        print("CoTEventHandler: Configured with TAKService and ChatManager")
    }

    // MARK: - Event Routing

    /// Handle a parsed CoT event and route to appropriate handlers.
    ///
    /// `source` (#180) tags the transport the event arrived on so the detail
    /// sheet can show "TAK: <server>" / "Mesh: Meshtastic" etc. When nil and the
    /// event came off a TAK server (serverId set), the server path resolves it to
    /// `.takServer(<name>)`; mesh ingest points pass `.mesh(...)` explicitly.
    func handle(event: CoTEventType, serverId: UUID? = nil, source: CoTSource? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            self.receivedEventCount += 1
            self.lastEventTime = Date()

            switch event {
            case .positionUpdate(let cotEvent):
                self.handlePositionUpdate(cotEvent, serverId: serverId, source: source)

            case .chatMessage(let message):
                self.handleChatMessage(message, serverId: serverId)

            case .emergencyAlert(let alert):
                self.handleEmergencyAlert(alert)

            case .waypoint(let cotEvent):
                self.handleWaypoint(cotEvent)

            case .unknown(let typeStr):
                self.handleUnknownEvent(typeStr)
            }
        }
    }

    // MARK: - Position Update Handler

    private func handlePositionUpdate(_ rawEvent: CoTEvent, serverId: UUID? = nil, source: CoTSource? = nil) {
        // #178 / #180 — stamp the wall-clock receive time and the transport the
        // point arrived on, so the detail sheet + staleness overlay have a
        // truthful "when did I last hear this, and over what link" signal. The
        // server path resolves the source from serverId → server name when the
        // caller didn't pass one; an explicit `source` (mesh ingest) wins.
        var event = rawEvent
        event.receivedAt = Date()
        if let source {
            event.source = source
        } else if event.source == nil {
            // No explicit source: it came off a TAK server connection.
            event.source = .takServer(takService?.serverName(for: serverId))
        }

        print("CoTEventHandler: Position update from \(event.detail.callsign) at (\(event.point.lat), \(event.point.lon))")

        latestPositionUpdate = event

        // CRITICAL: Check if takService reference is valid
        #if DEBUG
        if takService == nil {
            print("❌ CoTEventHandler: takService is NIL! Events cannot be added to cotEvents array!")
            print("   This means teammates will NOT appear on the map!")
        } else {
            print("✅ CoTEventHandler: takService is valid, adding event to cotEvents")
        }
        #endif

        // Update or add to cotEvents array (deduplicate by UID).
        // cotEvents is the single marker store — the map renders it directly.
        if let service = takService {
            if let existingIndex = service.cotEvents.firstIndex(where: { $0.uid == event.uid }) {
                // Update existing event with new position/data
                // #219: a live report of a mission item stays part of the mission.
                var updated = event
                updated.missions = service.cotEvents[existingIndex].missions
                service.cotEvents[existingIndex] = updated
                #if DEBUG
                print("   🔄 Updated existing event for UID: \(event.uid)")
                #endif
            } else {
                // Add new event
                service.cotEvents.append(event)
                #if DEBUG
                print("   ➕ Added new event for UID: \(event.uid)")
                #endif
            }

            #if DEBUG
            print("   📊 cotEvents now contains \(service.cotEvents.count) unique events")
            #endif

            // #137: a new report makes the contact fresh at once: back on the
            // map and out of the "not heard from" section, without waiting for
            // the monitor's next pass.
            ContactMaxAgeMonitor.shared.reportReceived(uid: event.uid)
        }

        // Feed ChatManager.participants from incoming PPLI/CoT so the
        // "KNOWN CONTACTS" section and New-Chat sheet are populated as soon as
        // other EUDs appear on the map.  Skip the user's own echoed PPLI so
        // they don't appear as a contact they can message themselves.
        let selfUID = PositionBroadcastService.shared.userUID
        guard event.uid != selfUID else {
            #if DEBUG
            print("   ℹ️ Skipping self-PPLI for participant feed (uid: \(event.uid))")
            #endif
            // Still publish / callback for map rendering — just skip participant write.
            positionUpdatePublisher.send(event)
            NotificationCenter.default.post(
                name: CoTEventHandler.positionUpdateNotification,
                object: self,
                userInfo: ["event": event]
            )
            // Plugin SDK — fire registered CoT handlers AFTER the core store
            // ingested the event (runs on main, same as the rest of handle()).
            _ = AppPluginHost.shared.dispatchCoT(event)
            takService?.onCoTReceived?(event)
            return
        }

        // Update participant info for chat, tagged with the source server so
        // the contact list + DM routing are server-aware (multi-server).
        //
        // Skip detected drones (RID-{uasId}) and locally-dropped point markers
        // (marker-{uuid}) from the participant/chat-contact feed.
        //
        // • RID- UIDs: drone detections from RemoteIdAppBridge / gyb sensor.
        //   They appear on the map and federate to servers but cannot receive DMs.
        //
        // • marker- UIDs: user-dropped tactical point markers (PointMarker.uid).
        //   They share the same CoT position-update pipeline when broadcast, but
        //   are static map annotations, not chat-capable EUDs.  Feeding them into
        //   ChatManager.participants causes them to appear in the Chat contact list
        //   and the New-Chat sheet — field report: Patrick Coyle 2026-06-12
        //   (Android #118 parity).
        if !event.uid.hasPrefix("RID-") && !event.uid.isDroppedPointMarkerUID {
            // Map the parsed event straight onto a ChatParticipant — the
            // previous implementation serialized the event back to XML just
            // to re-parse it with ChatXMLParser (the two parsers shared no
            // model). The presence XML never carried an endpoint, so a
            // direct mapping is equivalent.
            // #137: remember that this contact was saved from another operator's own
            // position report. That is what lets the contact max age age a saved
            // contact after the app restarts and the event store is empty
            // (ContactMaxAge.appliesTo(_ participant:)).
            let participant = ChatParticipant(
                id: event.uid,
                callsign: event.detail.callsign,
                lastSeen: event.time,
                isOnline: true,
                serverId: serverId,
                fromPositionReport: ContactMaxAge.appliesTo(event, selfUID: selfUID) ? true : nil
            )
            chatManager?.updateParticipant(participant)
            chatManager?.updateParticipantLastSeen(id: participant.id)
        }

        // Publish to Combine subscribers
        positionUpdatePublisher.send(event)

        // Post notification for map updates
        NotificationCenter.default.post(
            name: CoTEventHandler.positionUpdateNotification,
            object: self,
            userInfo: ["event": event]
        )

        // Plugin SDK — fire registered CoT handlers AFTER the core store
        // ingested the event (and after the core publishers). Handlers run on
        // main; a handler returning true marks the event consumed.
        _ = AppPluginHost.shared.dispatchCoT(event)

        // Trigger callback
        takService?.onCoTReceived?(event)
    }

    // MARK: - Chat Message Handler

    private func handleChatMessage(_ message: ChatMessage, serverId: UUID? = nil) {
        print("CoTEventHandler: Chat message from \(message.senderCallsign): \(message.messageText)")

        latestChatMessage = message

        // Forward to ChatManager with the source server for multi-server attribution
        chatManager?.receiveMessage(message, serverId: serverId)

        // Update sender's last seen
        chatManager?.updateParticipantLastSeen(id: message.senderId)

        // Publish to Combine subscribers
        chatMessagePublisher.send(message)

        // Post notification
        NotificationCenter.default.post(
            name: CoTEventHandler.chatMessageNotification,
            object: self,
            userInfo: ["message": message]
        )

        // Trigger callback
        takService?.onChatMessageReceived?(message)

        // Show local notification if app is in background
        if enableNotifications {
            showChatNotification(message)
        }
    }

    // MARK: - Emergency Alert Handler

    /// One alert is one notification. A TAK Server repeats an alert every few seconds until it is
    /// cancelled, and every copy comes through here: only the first copy of an alert shows a
    /// notification, the later ones update the entry in place, and the cancel takes the
    /// notification away. The operator's own alert, coming back from the server, shows none.
    private func handleEmergencyAlert(_ alert: EmergencyAlert) {
        print("CoTEventHandler: Emergency alert from \(alert.callsign) - \(alert.alertType.rawValue)")

        let received = clock()
        var isNewAlert = false

        if alert.cancel {
            // Remove cancelled alert
            activeEmergencies.removeAll { $0.uid == alert.uid }
            emergencyLastSeen[alert.uid] = nil
            print("CoTEventHandler: Emergency cancelled for \(alert.callsign)")
        } else {
            // Add or update active emergency
            let silence = emergencyLastSeen[alert.uid].map { received.timeIntervalSince($0) }
            if let index = activeEmergencies.firstIndex(where: { $0.uid == alert.uid }) {
                activeEmergencies[index] = alert
                // The entry is still there, but if its copies stopped long ago this is a new alert.
                isNewAlert = (silence ?? 0) > Self.emergencySilenceLimit
            } else {
                activeEmergencies.append(alert)
                isNewAlert = true
            }
            emergencyLastSeen[alert.uid] = received
        }

        // Publish to Combine subscribers
        emergencyAlertPublisher.send(alert)

        // Post notification
        NotificationCenter.default.post(
            name: CoTEventHandler.emergencyAlertNotification,
            object: self,
            userInfo: ["alert": alert]
        )

        if alert.cancel {
            notifications.removeNotifications(withIdentifiers: [Self.emergencyNotificationID(uid: alert.uid)])
        } else if isNewAlert, enableEmergencyAlerts,
                  !alert.isFromOperator(PositionBroadcastService.shared.userUID) {
            // Show critical notification for emergencies
            showEmergencyNotification(alert)
        }
    }

    /// The identifier of the notification of the alert with this uid: one per alert, so that a cancel
    /// can take it away.
    static func emergencyNotificationID(uid: String) -> String {
        "emergency-\(uid)"
    }

    // MARK: - Waypoint Handler

    private func handleWaypoint(_ event: CoTEvent) {
        print("CoTEventHandler: Waypoint received - \(event.detail.callsign)")

        // Import waypoint into WaypointManager
        _ = WaypointManager.shared.importFromCoT(
            uid: event.uid,
            type: event.type,
            coordinate: CLLocationCoordinate2D(latitude: event.point.lat, longitude: event.point.lon),
            callsign: event.detail.callsign,
            altitude: event.point.hae,
            remarks: event.detail.remarks
        )

        // #219: a mission's waypoint is drawn from cotEvents, so move it there too.
        if let service = takService,
           let index = service.cotEvents.firstIndex(where: { $0.uid == event.uid && !$0.missions.isEmpty }) {
            var updated = event
            updated.receivedAt = Date()
            updated.source = service.cotEvents[index].source
            updated.missions = service.cotEvents[index].missions
            updated.isOnlyFromMission = service.cotEvents[index].isOnlyFromMission
            service.cotEvents[index] = updated
        }

        // Publish to Combine subscribers
        waypointPublisher.send(event)

        // Post notification
        NotificationCenter.default.post(
            name: CoTEventHandler.waypointNotification,
            object: self,
            userInfo: ["event": event]
        )
    }

    // MARK: - Unknown Event Handler

    private func handleUnknownEvent(_ typeStr: String) {
        print("CoTEventHandler: Unknown event type: \(typeStr)")
        unknownEventPublisher.send(typeStr)
    }

    // MARK: - Notifications

    /// Shows a local notification. The first time, with nobody having decided yet, the system asks
    /// for permission first: an incoming chat message or an emergency alert is the moment its
    /// answer matters. Asked once; a "no" is respected.
    func deliver(_ request: UNNotificationRequest, kind: String) {
        let center = notifications
        let add = {
            center.add(request) { error in
                if let error = error {
                    print("CoTEventHandler: Failed to show \(kind) notification: \(error)")
                }
            }
        }
        center.authorizationStatus { status in
            guard NotificationPrompt.shouldAsk(status: status) else {
                add()
                return
            }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                if granted {
                    add()
                } else if let error = error {
                    print("CoTEventHandler: Notification permission error: \(error)")
                }
            }
        }
    }

    private func showChatNotification(_ message: ChatMessage) {
        let content = UNMutableNotificationContent()
        content.title = "Message from \(message.senderCallsign)"
        content.body = message.messageText
        content.sound = .default

        deliver(UNNotificationRequest(identifier: message.id, content: content, trigger: nil), kind: "chat")
    }

    private func showEmergencyNotification(_ alert: EmergencyAlert) {
        let content = UNMutableNotificationContent()
        content.title = "EMERGENCY ALERT"
        content.body = "\(alert.callsign): \(alert.alertType.rawValue)"
        if let message = alert.message {
            content.body += " - \(message)"
        }
        // Time Sensitive (entitlement in OmniTAKMobile.entitlements): the alert is shown through a
        // Focus and is not held for the notification summary. It was marked critical, which iOS
        // ignores without Apple's Critical Alerts entitlement, so it arrived as an ordinary
        // notification. The silent switch still mutes its sound; only a critical alert sounds then.
        content.sound = .default
        content.interruptionLevel = .timeSensitive

        deliver(UNNotificationRequest(identifier: Self.emergencyNotificationID(uid: alert.uid), content: content, trigger: nil), kind: "emergency")
    }

    // MARK: - Statistics

    func getStatistics() -> CoTEventStatistics {
        return CoTEventStatistics(
            totalEventsReceived: receivedEventCount,
            activeEmergencyCount: activeEmergencies.count,
            lastEventTime: lastEventTime
        )
    }

    // MARK: - Cleanup

    func clearEmergencies() {
        activeEmergencies.removeAll()
        emergencyLastSeen.removeAll()
    }

    func resetStatistics() {
        receivedEventCount = 0
        lastEventTime = nil
    }
}

// MARK: - Statistics Model

struct CoTEventStatistics {
    let totalEventsReceived: Int
    let activeEmergencyCount: Int
    let lastEventTime: Date?
}

// MARK: - The notification centre, behind a protocol

/// The notification centre as CoTEventHandler uses it. A protocol so that a test can record what is
/// asked of it, and when.
protocol NotificationCentering: AnyObject {
    func authorizationStatus(_ completion: @escaping (UNAuthorizationStatus) -> Void)
    func requestAuthorization(options: UNAuthorizationOptions, _ completion: @escaping (Bool, Error?) -> Void)
    func add(_ request: UNNotificationRequest, _ completion: @escaping (Error?) -> Void)
    /// Takes notifications away, shown or waiting, by identifier.
    func removeNotifications(withIdentifiers identifiers: [String])
}

/// The system's notification centre.
final class SystemNotificationCenter: NotificationCentering {
    func authorizationStatus(_ completion: @escaping (UNAuthorizationStatus) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { completion($0.authorizationStatus) }
    }

    func requestAuthorization(options: UNAuthorizationOptions, _ completion: @escaping (Bool, Error?) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: options, completionHandler: completion)
    }

    func add(_ request: UNNotificationRequest, _ completion: @escaping (Error?) -> Void) {
        UNUserNotificationCenter.current().add(request, withCompletionHandler: completion)
    }

    func removeNotifications(withIdentifiers identifiers: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}
