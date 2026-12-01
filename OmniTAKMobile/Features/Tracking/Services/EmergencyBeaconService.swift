//
//  EmergencyBeaconService.swift
//  OmniTAKMobile
//
//  Emergency beacon/SOS service for safety-critical situations
//  Generates and broadcasts emergency CoT messages following ATAK standards
//

import Foundation
import Combine
import CoreLocation
import UIKit
import AudioToolbox

// MARK: - Emergency Types

enum EmergencyType: String, CaseIterable {
    case alert911 = "911 Alert"
    case inContact = "In Contact"
    case alert = "Alert"
    case cancel = "Cancel"

    /// The CoT event type TAK Server and ATAK know the alert by. An In Contact alert used to go out as
    /// `a-f-G-U-C-I`, which other clients plot as a friendly infantry unit, not as an alert.
    var cotType: String {
        switch self {
        case .alert911:
            return "b-a-o-tbl"
        case .inContact:
            return "b-a-o-opn"
        case .alert:
            return "b-a-o-pan"
        case .cancel:
            return "b-a-o-can"
        }
    }

    /// What `<emergency type="...">` says on the wire. It is neither the `rawValue`, which is saved
    /// with the emergency and used by the screen, nor the label the screen shows: ATAK calls its
    /// general attention alert "Ring The Bell". nil for a cancel, which says `cancel="true"` instead.
    var wireDescription: String? {
        switch self {
        case .alert911:
            return "911 Alert"
        case .inContact:
            return "In Contact"
        case .alert:
            return "Ring The Bell"
        case .cancel:
            return nil
        }
    }

    var displayName: String {
        switch self {
        case .alert911:
            return "911 Emergency"
        case .inContact:
            return "In Contact"
        case .alert:
            return "Alert"
        case .cancel:
            return "Cancel Emergency"
        }
    }

    var icon: String {
        switch self {
        case .alert911:
            return "phone.fill"
        case .inContact:
            return "person.wave.2.fill"
        case .alert:
            return "exclamationmark.triangle.fill"
        case .cancel:
            return "xmark.circle.fill"
        }
    }

    var color: String {
        switch self {
        case .alert911:
            return "#FF0000"
        case .inContact:
            return "#FFA500"
        case .alert:
            return "#FF6600"
        case .cancel:
            return "#00FF00"
        }
    }

    var defaultMessage: String {
        switch self {
        case .alert911:
            return "EMERGENCY - NEED 911"
        case .inContact:
            return "IN CONTACT - NEED ASSISTANCE"
        case .alert:
            return "ALERT - ATTENTION NEEDED"
        case .cancel:
            return "EMERGENCY CANCELLED"
        }
    }
}

// MARK: - Emergency State

/// A position an alert was sent from. It is saved with the emergency, so a restart does not lose it.
struct EmergencyPosition: Codable, Equatable {
    var lat: Double
    var lon: Double
    var alt: Double
}

struct EmergencyState: Codable, Equatable {
    var isActive: Bool
    var type: String
    var message: String
    var activatedAt: Date?
    var lastBroadcast: Date?
    var broadcastCount: Int

    /// Which format of emergency wrote this state. This build writes `currentFormat` when an
    /// emergency is activated. nil in a state that was saved before the field existed.
    var format: Int? = nil

    /// True while the operator has cancelled an emergency and no server has taken the cancel yet.
    /// The state is not active then, so no alert is sent, but the cancel still has to go out: a
    /// server may be repeating the alert until it does. nil in a state saved before the field existed.
    var cancelPending: Bool? = nil

    /// The last known position an alert of this emergency was sent from, kept so that after a
    /// restart the alert, and a cancel that is still owed, go out from where the phone last was and
    /// not from 0,0 until it has a fix again. A pending cancel keeps it. A new emergency starts
    /// without one. nil in a state saved before the field existed.
    var lastPosition: EmergencyPosition? = nil

    /// The format this build writes when an emergency is activated.
    static let currentFormat = 2

    static var inactive: EmergencyState {
        EmergencyState(
            isActive: false,
            type: "",
            message: "",
            activatedAt: nil,
            lastBroadcast: nil,
            broadcastCount: 0
        )
    }

    /// Not active, with a cancel that no server has taken yet.
    static var awaitingCancel: EmergencyState {
        var state = EmergencyState.inactive
        state.cancelPending = true
        return state
    }
}

// MARK: - Restoring an Emergency at Launch

/// What to do with the emergency that was saved when the app last ran.
struct EmergencyRestore: Equatable {
    /// The state to hold, and to save when it differs from the one that was read.
    let state: EmergencyState
    /// True when the alert is sent again, as soon as there is a server to send it to.
    let resume: Bool
    /// True when a cancel is still owed: keep trying to send it, and send no alert.
    let retryCancel: Bool
    /// What `lastBroadcastStatus` says, when the operator should hear of something.
    let note: String?

    /// True when the operator has something to see and do about this at launch: an alert that goes
    /// on, or a cancel that is still owed. A cleared leftover is not: the note on the Emergency
    /// screen is enough.
    var needsAttention: Bool { resume || retryCancel }
}

extension EmergencyState {
    /// What `lastBroadcastStatus` says after a leftover is cleared. One sentence.
    static let leftoverNote = "An emergency alert left on by an earlier version of this app was never sent, and has been cleared."

    /// The rule for a saved emergency at launch:
    /// - Not active, no cancel owed: nothing.
    /// - A cancel is owed: keep trying to send it. No alert is sent.
    /// - Active, in this format or a later one, or active with anything counted as sent whatever
    ///   the format (the builds that could not send never counted a broadcast): it stays active and
    ///   the alert is sent again. ATAK does the same: an emergency lasts until the operator cancels it.
    /// - Active, with no usable format and nothing counted as sent: a leftover of a build that could
    ///   not send. It is cleared, saved as cleared, and nothing is sent. Such an emergency must never
    ///   turn into a real alert because the app was updated.
    ///
    /// There is no time limit and no automatic cancel: ending a real emergency by itself would be
    /// the worse mistake.
    static func restoring(_ saved: EmergencyState) -> EmergencyRestore {
        if saved.isActive {
            let inCurrentFormat = (saved.format ?? 0) >= currentFormat
            let sentSomething = saved.broadcastCount > 0
            guard inCurrentFormat || sentSomething else {
                return EmergencyRestore(state: .inactive, resume: false, retryCancel: false, note: leftoverNote)
            }
            // An active emergency owes no cancel: raising one drops it.
            var state = saved
            state.cancelPending = nil
            return EmergencyRestore(state: state, resume: true, retryCancel: false, note: nil)
        }
        if saved.cancelPending == true {
            return EmergencyRestore(state: saved, resume: false, retryCancel: true, note: EmergencyBeaconService.cancelPendingStatus)
        }
        return EmergencyRestore(state: saved, resume: false, retryCancel: false, note: nil)
    }
}

// MARK: - Emergency Beacon Service

class EmergencyBeaconService: ObservableObject {
    static let shared = EmergencyBeaconService()

    // Published state
    @Published var emergencyState: EmergencyState = .inactive
    @Published var isBroadcasting: Bool = false
    @Published var lastBroadcastStatus: String = ""

    // Configuration
    //
    // The alert is repeated every 30 s and goes stale after 120 s. A TAK Server repeats a stored
    // alert by itself until it is cancelled, but a server without that repeater, or a client
    // that joins late, depends on the phone saying it again.
    static let broadcastInterval: TimeInterval = 30
    static let staleTime: TimeInterval = 120
    static let userDefaultsKey = "com.omnitak.emergencyState"

    /// What `lastBroadcastStatus` says while a cancel is waiting for a server to take it.
    static let cancelPendingStatus = "Cancelled. The cancel will be sent when a server connection is back."

    /// What it says when an emergency is cancelled before anything was ever sent for it.
    static let neverSentStatus = "Emergency cancelled. No alert had been sent."

    // Services
    private var takService: TAKService?

    /// Nothing in the app ever called `configure(takService:locationManager:)`,
    /// so every emergency broadcast failed with "TAKService not configured"
    /// (both the Emergency tool and a speaker-mic emergency button). Fall back
    /// to the app-wide TAK service and the app's own location.
    private var effectiveTAKService: TAKService { takService ?? TAKService.shared }

    /// A position as the phone reports it: latitude, longitude and altitude.
    typealias PositionFix = (lat: Double, lon: Double, alt: Double)

    /// Last position seen while an emergency was being broadcast, for when the
    /// fix is lost mid-emergency. Only in memory: a restart starts without it.
    private var lastKnownCoordinate: PositionFix?

    /// The phone's live position fix, or nil when it has none. The beacon's own location manager
    /// when there is one, and otherwise the app's. A test replaces it to drive the fix.
    lazy var liveFix: () -> PositionFix? = { [unowned self] in
        if let c = self.locationManager?.location {
            return (c.latitude, c.longitude, self.locationManager?.altitude ?? 0)
        } else if let l = LocationManager.shared.location {
            return (l.coordinate.latitude, l.coordinate.longitude, l.altitude)
        }
        return nil
    }

    /// The position for the next broadcast or cancel, in this order: the live fix, the last position
    /// seen in this run, the last position an alert of this emergency was sent from (saved with it,
    /// so a restart keeps it), and otherwise none. `known == false` means none: the CoT then goes
    /// out at 0,0 marked "position unknown" (ce/le 9999999) rather than as a confident point. A
    /// resumed alert can be sent before the phone has a fix again, and it must not replace the
    /// good position a server already holds with 0,0. Broadcasts repeat every `broadcastInterval`
    /// and re-read this, so the alert moves to the real position on the first broadcast after a fix.
    private var currentCoordinate: (lat: Double, lon: Double, alt: Double, known: Bool) {
        if let f = liveFix() {
            lastKnownCoordinate = f
            return (f.lat, f.lon, f.alt, true)
        }
        if let k = lastKnownCoordinate { return (k.lat, k.lon, k.alt, true) }
        if let saved = emergencyState.lastPosition { return (saved.lat, saved.lon, saved.alt, true) }
        return (0, 0, 0, false)
    }

    /// The best position the phone has now, if it has one.
    private var knownPosition: EmergencyPosition? {
        let pos = currentCoordinate
        return pos.known ? EmergencyPosition(lat: pos.lat, lon: pos.lon, alt: pos.alt) : nil
    }
    private var locationManager: BeaconLocationManager?
    private var broadcastTimer: Timer?

    /// Waits for a server link after a restart, so the alert goes out as soon as there is one.
    private var alertLinkWatch: LinkWatch?

    /// The 30 s retry of a cancel that no server has taken, and the wait for a link to try it on.
    private var cancelTimer: Timer?
    private var cancelLinkWatch: LinkWatch?

    /// True at launch when the emergency that was left on has been picked up again, or a cancel is
    /// still owed: the map presents the Emergency screen for it, once. Only `restore` at launch sets
    /// it; `takeLaunchAttention()` reads and clears it.
    private(set) var launchAttentionPending = false

    /// True while a cancel that no server has taken is being retried. Internal for tests.
    var isRetryingCancel: Bool { cancelTimer != nil }

    /// Waits for a server link: calls `attempt` each time TAKService reports one (`connectionState`,
    /// which is derived from the live connections `sendCoT` uses) until it returns true. Letting go
    /// of it ends the wait.
    private final class LinkWatch {
        private var subscription: AnyCancellable?

        init(_ service: TAKService, attempt: @escaping () -> Bool) {
            subscription = service.$connectionState
                .map { $0.isConnected }
                .removeDuplicates()
                .filter { $0 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    if attempt() { self?.subscription = nil }
                }
        }
    }

    // User info
    // Single operator source (PositionBroadcastService), read at
    // CoT-build time. No cached copy, no divergent default.
    private var userCallsign: String { PositionBroadcastService.shared.userCallsign }

    /// The uid of the operator's own position report. The alert is named after it, and links to it.
    private var selfUID: String { PositionBroadcastService.shared.userUID }

    private init() {
        restore(Self.savedState(), atLaunch: true)
    }

    // MARK: - Configuration

    func configure(takService: TAKService, locationManager: BeaconLocationManager) {
        self.takService = takService
        self.locationManager = locationManager

        // Resume broadcasting if emergency was active
        if emergencyState.isActive {
            startBroadcasting()
        }
    }

    // MARK: - Emergency Activation

    /// - Parameter playSound: false for a hardware trigger (e.g. a speaker-mic
    ///   emergency key): the system alert sound plays at full volume through
    ///   the active audio route — straight into the operator's speaker-mic —
    ///   and a man-down / covert trigger shouldn't sound at all. The phone
    ///   still vibrates.
    func activateEmergency(type: EmergencyType, message: String? = nil, playSound: Bool = true) {
        let finalMessage = message ?? type.defaultMessage

        // A cancel that was still waiting to go out is dropped: the alert has the same uid, so the
        // server simply has an active alert again.
        stopCancelRetries()

        emergencyState = EmergencyState(
            isActive: true,
            type: type.rawValue,
            message: finalMessage,
            activatedAt: Date(),
            lastBroadcast: nil,
            broadcastCount: 0,
            format: EmergencyState.currentFormat
        )

        saveState()
        startBroadcasting()

        // Provide haptic feedback
        provideHapticFeedback(.heavy)
        if playSound { playAlertSound() }
        else { AudioServicesPlaySystemSound(SystemSoundID(kSystemSoundID_Vibrate)) }

        // Send initial broadcast immediately
        sendEmergencyBroadcast()

        print("EMERGENCY ACTIVATED: \(type.displayName) - \(finalMessage)")
    }

    /// The operator cancels. There are three cases:
    /// - Nothing was ever handed to a server for this emergency: it ends at once and nothing is sent.
    /// - A server takes the cancel: it ends, and the status says when the cancel was sent.
    /// - No server takes it: the emergency is over on the phone but the cancel is still owed. It is
    ///   saved as pending, and retried when a link comes up and every 30 s until a server takes it.
    /// In every case the phone sends no further alert for this emergency from here on.
    func cancelEmergency() {
        guard emergencyState.isActive else { return }

        stopBroadcasting()

        guard emergencyState.broadcastCount > 0 else {
            emergencyState = .inactive
            saveState()
            lastBroadcastStatus = Self.neverSentStatus
            provideHapticFeedback(.medium)
            print("EMERGENCY CANCELLED (nothing had been sent)")
            return
        }

        if sendCancellationBroadcast() {
            finishCancel()
        } else {
            var pending = EmergencyState.awaitingCancel
            pending.lastPosition = knownPosition
            emergencyState = pending
            saveState()
            lastBroadcastStatus = Self.cancelPendingStatus
            provideHapticFeedback(.heavy)
            retryCancelUntilTaken()
            print("EMERGENCY CANCELLED: the cancel is waiting for a server")
        }
    }

    /// A server has the cancel: the emergency is over.
    private func finishCancel() {
        stopBroadcasting()
        stopCancelRetries()
        emergencyState = .inactive
        saveState()
        lastBroadcastStatus = "Cancel sent at \(formattedTime(Date()))"

        // Provide feedback
        provideHapticFeedback(.medium)

        print("EMERGENCY CANCELLED")
    }

    /// One retry of a cancel that no server has taken: the 30 s timer and a link coming up both
    /// call it. Internal so that a test can drive a retry without waiting. True when a server took
    /// the cancel.
    @discardableResult
    func retryPendingCancel() -> Bool {
        guard emergencyState.cancelPending == true, !emergencyState.isActive else { return false }
        guard sendCancellationBroadcast() else { return false }
        finishCancel()
        return true
    }

    private func retryCancelUntilTaken() {
        stopCancelRetries()
        cancelTimer = Timer.scheduledTimer(withTimeInterval: Self.broadcastInterval, repeats: true) { [weak self] _ in
            self?.retryPendingCancel()
        }
        cancelLinkWatch = LinkWatch(effectiveTAKService) { [weak self] in
            // Nothing left to send (a new emergency, or the cancel went out): stop waiting.
            guard let self = self, self.emergencyState.cancelPending == true else { return true }
            return self.retryPendingCancel()
        }
    }

    private func stopCancelRetries() {
        cancelTimer?.invalidate()
        cancelTimer = nil
        cancelLinkWatch = nil
    }

    /// Ends the emergency, and any cancel that is owed, on this phone only. No cancel is sent, so a
    /// server that was given the alert keeps repeating it. It also forgets the last position seen.
    /// For tests, which must never leave an emergency or a pending cancel saved, or let one test's
    /// fix reach the next.
    func discardEmergency() {
        stopBroadcasting()
        stopCancelRetries()
        emergencyState = .inactive
        saveState()
        lastBroadcastStatus = ""
        launchAttentionPending = false
        lastKnownCoordinate = nil
    }

    // MARK: - Restoring an Emergency

    /// Applies the restore rule (`EmergencyState.restoring`) to an emergency that was saved when
    /// the app last ran: `init` does this with what it reads from disk, so an alert left on, or a
    /// cancel still owed, is picked up at launch. Internal so that a test can hand it a state of
    /// its own. `atLaunch` is true only for `init`'s call.
    func restore(_ saved: EmergencyState, atLaunch: Bool = false) {
        let decision = EmergencyState.restoring(saved)
        print("Saved emergency: active=\(saved.isActive) cancelPending=\(saved.cancelPending == true) format=\(saved.format.map(String.init) ?? "none") sent=\(saved.broadcastCount) resume=\(decision.resume) retryCancel=\(decision.retryCancel)")

        emergencyState = decision.state
        if decision.state != saved { saveState() }
        if let note = decision.note { lastBroadcastStatus = note }
        if atLaunch { launchAttentionPending = decision.needsAttention }

        if decision.resume {
            resumeBroadcasting()
        } else if broadcastTimer != nil {
            stopBroadcasting()
        }
        if decision.retryCancel {
            resumeCancelling()
        } else if cancelTimer != nil {
            stopCancelRetries()
        }
    }

    /// True the first time it is asked after a launch that needs the operator's attention, and false
    /// after that: the map presents the Emergency screen once, and never during normal use.
    func takeLaunchAttention() -> Bool {
        let pending = launchAttentionPending
        launchAttentionPending = false
        return pending
    }

    /// The emergency was on when the app last ran, and is still on: keep sending it, every 30 s, and
    /// send it as soon as there is a server to send it to.
    private func resumeBroadcasting() {
        // The timer belongs on the main run loop; on any other thread it would never fire.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.resumeBroadcasting() }
            return
        }
        startBroadcasting()
        sendOnceALinkIsUp()
    }

    /// Sends the alert at once when some server link is up. Otherwise it waits for TAKService to
    /// publish one. An alert that is refused when the link comes up leaves the watch in place for
    /// the next one; the 30 s timer is the backstop.
    private func sendOnceALinkIsUp() {
        alertLinkWatch = nil
        let service = effectiveTAKService
        if service.isConnected, sendEmergencyBroadcast() { return }

        alertLinkWatch = LinkWatch(service) { [weak self] in
            // Nothing left to send (the emergency was cancelled): stop waiting.
            guard let self = self, self.emergencyState.isActive else { return true }
            return self.sendEmergencyBroadcast()
        }
    }

    /// A cancel was owed when the app last ran, and still is: send it at once when some server link
    /// is up, and otherwise retry it as in the session that cancelled.
    private func resumeCancelling() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.resumeCancelling() }
            return
        }
        if effectiveTAKService.isConnected, retryPendingCancel() { return }
        retryCancelUntilTaken()
    }

    // MARK: - Broadcasting

    private func startBroadcasting() {
        guard broadcastTimer == nil else { return }

        isBroadcasting = true

        // Schedule periodic broadcasts
        broadcastTimer = Timer.scheduledTimer(withTimeInterval: Self.broadcastInterval, repeats: true) { [weak self] _ in
            self?.sendEmergencyBroadcast()
        }

        print("Started emergency broadcasting (interval: \(Self.broadcastInterval)s)")
    }

    private func stopBroadcasting() {
        broadcastTimer?.invalidate()
        broadcastTimer = nil
        alertLinkWatch = nil
        isBroadcasting = false

        print("Stopped emergency broadcasting")
    }

    /// The timer's tick, and the alert sent on activation. Internal so that a test can drive a
    /// re-broadcast without waiting `broadcastInterval`. True when a server was given the alert.
    @discardableResult
    func sendEmergencyBroadcast() -> Bool {
        guard emergencyState.isActive else { return false }
        let takService = effectiveTAKService

        // Get current location
        let pos = currentCoordinate

        // Generate CoT XML
        let xml = Self.buildCoT(
            type: EmergencyType(rawValue: emergencyState.type) ?? .alert,
            message: emergencyState.message,
            callsign: userCallsign,
            selfUID: selfUID,
            latitude: pos.lat,
            longitude: pos.lon,
            altitude: pos.alt,
            positionKnown: pos.known
        )

        // Send via TAKService
        if takService.sendCoT(xml: xml) {
            emergencyState.lastBroadcast = Date()
            emergencyState.broadcastCount += 1
            if pos.known { emergencyState.lastPosition = EmergencyPosition(lat: pos.lat, lon: pos.lon, alt: pos.alt) }
            saveState()

            lastBroadcastStatus = "Broadcast #\(emergencyState.broadcastCount) sent at \(formattedTime(Date()))"
            print("Emergency broadcast #\(emergencyState.broadcastCount) sent")

            // Provide subtle haptic feedback for each broadcast
            provideHapticFeedback(.light)
            return true
        } else {
            lastBroadcastStatus = "Failed to send broadcast"
            print("Failed to send emergency broadcast")
            return false
        }
    }

    /// Sends the cancel of the alert. True when a server was given it.
    private func sendCancellationBroadcast() -> Bool {
        let pos = currentCoordinate

        let xml = Self.buildCoT(
            type: .cancel,
            message: "",
            callsign: userCallsign,
            selfUID: selfUID,
            latitude: pos.lat,
            longitude: pos.lon,
            altitude: pos.alt,
            positionKnown: pos.known
        )

        let handedOver = effectiveTAKService.sendCoT(xml: xml)
        print(handedOver ? "Cancellation broadcast sent" : "Cancellation broadcast not sent: no server connection")
        return handedOver
    }

    // MARK: - CoT XML Generation

    /// The uid of an operator's emergency, in ATAK's form: the uid of their own position report and
    /// "-9-1-1". The alert, each re-broadcast and the cancel all carry it. That is what lets a TAK
    /// Server's repeater and a receiving ATAK see one alert that is updated in place and ended by
    /// the cancel. A new uid per broadcast makes each one an alert of its own, and a cancel under
    /// yet another uid ends none of them.
    static func alertUID(selfUID: String) -> String {
        selfUID + "-9-1-1"
    }

    /// The CoT for an alert, or for its cancel when `type` is `.cancel`, as ATAK builds them. Pure:
    /// everything it says comes in as an argument.
    ///
    /// - The alert carries a `<link>` back to the operator's own position report (a receiving ATAK
    ///   drops an alert without one), a `<contact>` named `<callsign>-Alert`, the `<emergency>`
    ///   element with the callsign as its text, and the operator's message as `<remarks>`.
    /// - The cancel carries `<emergency cancel="true">` and nothing else: the repeater and the
    ///   receivers end the alert of the same uid on it. It has no remarks, so `message` is not used.
    /// - Without a position fix the point is 0,0 with ce/le 9999999, and the remarks say so.
    static func buildCoT(
        type: EmergencyType,
        message: String,
        callsign: String,
        selfUID: String,
        latitude: Double,
        longitude: Double,
        altitude: Double,
        positionKnown: Bool,
        time: Date = Date()
    ) -> String {
        let name = callsign.xmlEscaped
        let lines: [String]
        if let description = type.wireDescription {
            let remark = positionKnown ? message : message + " (position unknown, no GPS fix yet)"
            lines = [
                "<link uid=\"\(selfUID.xmlEscaped)\" type=\"\(PositionBroadcastService.selfCoTType.xmlEscaped)\" relation=\"p-p\"/>",
                "<contact callsign=\"\(name)-Alert\"/>",
                "<emergency type=\"\(description.xmlEscaped)\">\(name)</emergency>",
                "<remarks>\(remark.xmlEscaped)</remarks>",
            ]
        } else {
            lines = ["<emergency cancel=\"true\">\(name)</emergency>"]
        }

        return CoTXMLBuilder.buildEvent(
            uid: alertUID(selfUID: selfUID),
            type: type.cotType,
            how: "h-g-i-g-o",
            time: time,
            staleAfter: Self.staleTime,
            lat: latitude,
            lon: longitude,
            hae: altitude,
            ce: positionKnown ? 9999 : 9_999_999,
            le: positionKnown ? 9999 : 9_999_999,
            detail: lines.map { "        " + $0 }.joined(separator: "\n")
        )
    }

    // MARK: - Persistence

    private func saveState() {
        if let encoded = try? JSONEncoder().encode(emergencyState) {
            UserDefaults.standard.set(encoded, forKey: Self.userDefaultsKey)
        }
    }

    /// The emergency saved when the app last ran, or inactive when none was. What `init` reads;
    /// internal so that a test can feed what it wrote to disk through `restore`.
    static func savedState() -> EmergencyState {
        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey),
              let state = try? JSONDecoder().decode(EmergencyState.self, from: data) else {
            return .inactive
        }
        return state
    }

    // MARK: - Feedback

    private func provideHapticFeedback(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }

    private func playAlertSound() {
        // Play system alert sound
        AudioServicesPlaySystemSound(SystemSoundID(1005)) // SMS tone

        // Vibrate for emphasis
        AudioServicesPlaySystemSound(SystemSoundID(kSystemSoundID_Vibrate))
    }

    // MARK: - Helpers

    private func formattedTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    var timeSinceActivation: String {
        guard let activatedAt = emergencyState.activatedAt else { return "N/A" }
        let elapsed = Date().timeIntervalSince(activatedAt)
        let minutes = Int(elapsed / 60)
        let seconds = Int(elapsed.truncatingRemainder(dividingBy: 60))
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var currentEmergencyType: EmergencyType? {
        guard emergencyState.isActive else { return nil }
        return EmergencyType(rawValue: emergencyState.type)
    }
}

// MARK: - Location Manager Protocol (if not already defined)

protocol LocationManagerProtocol {
    var location: CLLocationCoordinate2D? { get }
}

// Simple location wrapper for compatibility
class BeaconLocationManager: ObservableObject {
    @Published var location: CLLocationCoordinate2D?
    @Published var altitude: Double = 0.0

    private let clLocationManager = CLLocationManager()

    init() {
        clLocationManager.desiredAccuracy = kCLLocationAccuracyBest
        clLocationManager.requestWhenInUseAuthorization()
        clLocationManager.startUpdatingLocation()

        // Update location periodically
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            if let clLocation = self?.clLocationManager.location {
                self?.location = clLocation.coordinate
                self?.altitude = clLocation.altitude
            }
        }
    }
}
