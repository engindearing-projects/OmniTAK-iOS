//
//  NativePTTManager.swift
//  OmniTAKMobile
//
//  X Voice on Apple's PushToTalk framework. The system owns:
//   - the PTT channel shown in the lock screen / Dynamic Island / Control
//     Center, with its own Talk button,
//   - the audio session: it ACTIVATES it when a transmission starts or a
//     remote participant is set, and deactivates it afterwards. The app never
//     calls AVAudioSession.setActive itself — it starts its audio engine in
//     channelManager(_:didActivate:) and stops it in didDeactivate,
//   - background transmit: a transmission can start in the background from a
//     Bluetooth accessory event (CoreBluetooth, `bluetooth-central`) or a
//     hands-free button; reception is signalled with
//     setActiveRemoteParticipant.
//
//  One system channel represents X Voice (both slots); its descriptor shows
//  the slot channel names. The Mumble connection, slot rules, TX state
//  machine and BLE buttons are unchanged — this class only bridges them to
//  the system.
//
//  Requires the com.apple.developer.push-to-talk entitlement and the
//  `push-to-talk` and `audio` UIBackgroundModes entries (`audio` lets the
//  system activate the session in the background). The channel manager must be created
//  at app launch (the plugin activates at launch); a channel can only be
//  joined while the app is in the foreground.
//

import Foundation
import PushToTalk
import AVFoundation
import UIKit

final class NativePTTManager: NSObject {
    /// Stable channel id so the system can restore the channel after a relaunch.
    /// 6A1C4E2B-9D3F-4B8A-A5E7-0C2D7F1B3E91, built from its bytes (can't fail).
    static let channelUUID = UUID(uuid: (0x6A, 0x1C, 0x4E, 0x2B, 0x9D, 0x3F, 0x4B, 0x8A,
                                         0xA5, 0xE7, 0x0C, 0x2D, 0x7F, 0x1B, 0x3E, 0x91))

    // Callbacks to the voice controller (always on main).
    var onTransmitBegan: ((PTChannelTransmitRequestSource) -> Void)?
    var onTransmitEnded: ((PTChannelTransmitRequestSource) -> Void)?
    var onTransmitFailed: ((Error) -> Void)?
    var onAudioActivated: (() -> Void)?
    var onAudioDeactivated: (() -> Void)?
    var onLeftChannel: ((PTChannelLeaveReason) -> Void)?
    var onJoinedChannel: (() -> Void)?
    var onJoinFailed: ((Error) -> Void)?

    private var manager: PTChannelManager?
    private(set) var isJoined = false
    /// Transmit state machine (see TransmitGate): quick taps, refused stops,
    /// queued re-presses. This class only carries out its actions.
    private var gate = TransmitGate()
    var isTransmitting: Bool { gate.isTransmitting }
    private var currentDescriptorName = "X Voice"
    private var participantName: String?
    private var pendingJoin = false
    private var foregroundObserver: NSObjectProtocol?

    // MARK: - Setup

    /// Create the channel manager. Call at launch (plugin activation).
    func setUp() {
        PTChannelManager.channelManager(delegate: self, restorationDelegate: self) { [weak self] mgr, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let error = error {
                    print("[NativePTT] channel manager unavailable: \(error)")
                    return
                }
                self.manager = mgr
                print("[NativePTT] channel manager ready (active channel: \(mgr?.activeChannelUUID?.uuidString ?? "none"))")
                if mgr?.activeChannelUUID == Self.channelUUID {
                    self.isJoined = true
                    // iOS kept the Talk channel after OmniTAK closed and
                    // relaunched it in the background. Voice doesn't run until
                    // OmniTAK is opened, so leave instead of showing a channel
                    // nobody can hear on. It's rejoined when voice connects.
                    if Self.keepsRestoredChannel(appState: UIApplication.shared.applicationState) {
                        self.configureChannel()
                    } else {
                        print("[NativePTT] leaving the Talk channel iOS restored in the background")
                        self.leave()
                    }
                }
                if self.pendingJoin { self.join(name: self.currentDescriptorName) }
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.pendingJoin else { return }
            self.join(name: self.currentDescriptorName)
        }
    }

    deinit {
        if let o = foregroundObserver { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: - Channel

    /// Join (or keep) the X Voice system channel. Only possible in the
    /// foreground; otherwise it is retried when the app becomes active.
    func join(name: String) {
        currentDescriptorName = name
        guard let mgr = manager else { pendingJoin = true; return }
        if isJoined { updateDescriptor(name: name); return }
        guard UIApplication.shared.applicationState == .active else {
            pendingJoin = true
            print("[NativePTT] join deferred until the app is in the foreground")
            return
        }
        pendingJoin = false
        print("[NativePTT] joining channel '\(name)'")
        mgr.requestJoinChannel(channelUUID: Self.channelUUID, descriptor: descriptor(name))
    }

    /// A channel iOS restores at launch is kept only if OmniTAK was opened.
    /// This is asked once the channel manager is ready, well after launch,
    /// when the app state can be trusted.
    static func keepsRestoredChannel(appState: UIApplication.State) -> Bool {
        appState != .background
    }

    func leave() {
        pendingJoin = false
        guard let mgr = manager, isJoined else { return }
        mgr.leaveChannel(channelUUID: Self.channelUUID)
    }

    /// Give iOS a moment to confirm the leave. Used as OmniTAK quits: the
    /// leave is a request to the system, and a process that exits before it
    /// lands keeps its Talk channel (and the blue Talk pill) until iOS next
    /// relaunches the app. Main thread; runs the run loop so the delegate's
    /// answer can arrive.
    func waitUntilLeft(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while isJoined, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        print("[NativePTT] \(isJoined ? "still in the Talk channel as OmniTAK quits" : "Talk channel left before OmniTAK quits")")
    }

    func updateDescriptor(name: String) {
        currentDescriptorName = name
        guard let mgr = manager, isJoined else { return }
        mgr.setChannelDescriptor(descriptor(name), channelUUID: Self.channelUUID) { err in
            if let err = err { print("[NativePTT] descriptor update failed: \(err)") }
        }
    }

    private func descriptor(_ name: String) -> PTChannelDescriptor {
        PTChannelDescriptor(name: name, image: UIImage(named: "XVoiceSpeakerMic"))
    }

    private func configureChannel() {
        guard let mgr = manager else { return }
        // Full duplex: incoming audio keeps playing while transmitting, and an
        // active remote participant does not block the Talk button.
        mgr.setTransmissionMode(.fullDuplex, channelUUID: Self.channelUUID) { err in
            if let err = err { print("[NativePTT] full-duplex mode failed: \(err)") }
        }
    }

    /// Mirror the Mumble connection in the system UI.
    func setServiceStatus(_ status: PTServiceStatus) {
        guard let mgr = manager, isJoined else { return }
        mgr.setServiceStatus(status, channelUUID: Self.channelUUID) { _ in }
    }

    // MARK: - Transmit / receive

    func beginTransmitting() {
        guard manager != nil, isJoined else {
            onTransmitFailed?(NSError(domain: "NativePTT", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "X Voice channel not joined"]))
            return
        }
        run(gate.press(now: Date()))
    }

    /// A release, or any abort of the current press.
    func stopTransmitting() {
        run(gate.release())
    }

    /// Carry out the gate's actions. `systemSource`: the framework's source
    /// for a system-initiated begin/end, passed through to the controller.
    private func run(_ actions: [TransmitGate.Action], systemSource: PTChannelTransmitRequestSource? = nil) {
        for action in actions {
            switch action {
            case .requestBegin:
                guard let mgr = manager, isJoined else { continue }
                mgr.requestBeginTransmitting(channelUUID: Self.channelUUID)
            case .requestStop:
                guard let mgr = manager, isJoined else { continue }
                mgr.stopTransmitting(channelUUID: Self.channelUUID)
            case .scheduleStopRetry:
                DispatchQueue.main.asyncAfter(deadline: .now() + TransmitGate.stopRetryDelay) { [weak self] in
                    guard let self = self else { return }
                    self.run(self.gate.stopRetryFired())
                }
            case .notifyBegan(let source):
                onTransmitBegan?(source == .ours ? .developerRequest : (systemSource ?? .unknown))
            case .notifyEnded(let source):
                onTransmitEnded?(source == .ours ? .developerRequest : (systemSource ?? .unknown))
            case .log(let message):
                print("[NativePTT] \(VoiceAudioEngine.ts()) \(message)")
            }
        }
    }

    /// Incoming audio: name the talker (the system UI shows it and activates
    /// the audio session). nil when nobody is talking any more.
    func setActiveRemoteParticipant(_ name: String?, isRetry: Bool = false) {
        guard let mgr = manager, isJoined, name != participantName else { return }
        // Recorded now so rapid repeats don't re-send, but rolled back if the
        // system refuses — otherwise a failed set blocked every retry with the
        // same name, and a failed clear left the system holding the session
        // while we believed nobody was talking.
        let previous = participantName
        participantName = name
        let p = name.map { PTParticipant(name: $0, image: nil) }
        mgr.setActiveRemoteParticipant(p, channelUUID: Self.channelUUID) { [weak self] err in
            guard let err = err else { return }
            DispatchQueue.main.async {
                guard let self = self else { return }
                print("[NativePTT] set participant \(name ?? "nil") failed: \(err)")
                // Only undo our own change, not a newer one made meanwhile.
                guard self.participantName == name else { return }
                self.participantName = previous
                if name == nil, !isRetry {
                    // A clear must not be lost: try once more shortly.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self = self, self.participantName == previous else { return }
                        self.setActiveRemoteParticipant(nil, isRetry: true)
                    }
                }
            }
        }
    }

    var hasRemoteParticipant: Bool { participantName != nil }
}

// MARK: - Join failures

extension NativePTTManager {
    /// What the voice panel says when the system Talk channel can't be joined.
    /// Without it, a failed join was silent: PTT simply didn't work.
    /// iOS lets one app at a time hold a Talk channel, and the channel stays
    /// held after that app quits, so the usual cause is another push-to-talk
    /// app (or another OmniTAK build on the same phone).
    static func joinFailureNotice(for error: Error) -> String {
        if (error as? PTChannelError)?.code == .channelLimitReached {
            return "Another push-to-talk app is holding iOS's Talk channel, so X Voice can't join it. Leave the channel in that app, then come back to OmniTAK."
        }
        return "X Voice couldn't join iOS's Talk channel (\(error.localizedDescription)). It will try again when OmniTAK is back in front."
    }
}

// MARK: - PTChannelManagerDelegate

extension NativePTTManager: PTChannelManagerDelegate {
    func channelManager(_ channelManager: PTChannelManager, didJoinChannel channelUUID: UUID, reason: PTChannelJoinReason) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isJoined = true
            print("[NativePTT] joined channel (reason \(reason.rawValue))")
            self.configureChannel()
            self.onJoinedChannel?()
        }
    }

    func channelManager(_ channelManager: PTChannelManager, didLeaveChannel channelUUID: UUID, reason: PTChannelLeaveReason) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isJoined = false
            self.gate.reset()
            self.participantName = nil
            // Removed by the system (not by the operator or by us): rejoin on
            // the next foreground, or every press fails with "not joined".
            if reason == .systemPolicy || reason == .unknown { self.pendingJoin = true }
            print("[NativePTT] left channel (reason \(reason.rawValue))")
            self.onLeftChannel?(reason)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, channelUUID: UUID, didBeginTransmittingFrom source: PTChannelTransmitRequestSource) {
        let t = VoiceAudioEngine.ts()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            print("[NativePTT] \(t) transmit began (source \(source.rawValue))")
            self.run(self.gate.didBegin(Self.transmitSource(source)), systemSource: source)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, channelUUID: UUID, didEndTransmittingFrom source: PTChannelTransmitRequestSource) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            print("[NativePTT] transmit ended (source \(source.rawValue))")
            // Notify first: the controller may abort a queued press (release()).
            self.run(self.gate.didEnd(Self.transmitSource(source)), systemSource: source)
            self.run(self.gate.afterEndNotified(now: Date()))
        }
    }

    private static func transmitSource(_ source: PTChannelTransmitRequestSource) -> TransmitSource {
        source == .developerRequest ? .ours : .system
    }

    func channelManager(_ channelManager: PTChannelManager, receivedEphemeralPushToken pushToken: Data) {
        // X Voice receives over its live Mumble connection, not APNs PTT
        // pushes; the token is not sent anywhere.
        print("[NativePTT] received ephemeral push token (unused, \(pushToken.count) bytes)")
    }

    func incomingPushResult(channelManager: PTChannelManager, channelUUID: UUID, pushPayload: [String: Any]) -> PTPushResult {
        // Not expected (no PTT push server). Show a generic participant rather
        // than leaving the channel.
        let name = (pushPayload["activeSpeaker"] as? String) ?? "X Voice"
        return .activeRemoteParticipant(PTParticipant(name: name, image: nil))
    }

    func channelManager(_ channelManager: PTChannelManager, didActivate audioSession: AVAudioSession) {
        let t = VoiceAudioEngine.ts()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            print("[NativePTT] \(t) audio session ACTIVATED by the system")
            self.onAudioActivated?()
        }
    }

    func channelManager(_ channelManager: PTChannelManager, didDeactivate audioSession: AVAudioSession) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            print("[NativePTT] audio session deactivated by the system")
            self.onAudioDeactivated?()
        }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToJoinChannel channelUUID: UUID, error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            print("[NativePTT] failed to join channel: \(error)")
            self.pendingJoin = true   // retry on next foreground
            self.onJoinFailed?(error)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToBeginTransmittingInChannel channelUUID: UUID, error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.gate.failedToBegin()
            print("[NativePTT] failed to begin transmitting: \(error)")
            self.onTransmitFailed?(error)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToStopTransmittingInChannel channelUUID: UUID, error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            print("[NativePTT] failed to stop transmitting: \(error)")
            self.run(self.gate.failedToStop())
        }
    }
}

// MARK: - PTChannelRestorationDelegate

extension NativePTTManager: PTChannelRestorationDelegate {
    func channelDescriptor(restoredChannelUUID channelUUID: UUID) -> PTChannelDescriptor {
        descriptor(currentDescriptorName)
    }
}
