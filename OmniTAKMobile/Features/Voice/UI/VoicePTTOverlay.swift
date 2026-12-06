//
//  VoicePTTOverlay.swift
//  OmniTAKMobile
//
//  The on-screen push-to-talk panel, mounted on BOTH map engines through the
//  plugin SDK's `registerMapOverlay` hook. A vertical stack near the middle of
//  the screen edge (right by default; left via Voice settings):
//
//    PTT 1  — always present while the plugin is on; hold to transmit (VS1)
//    PTT 2  — only once a second channel is chosen; hold to transmit (VS2)
//
//  Buttons only, to save map space. Channels and settings open from the
//  "Voice" item in the bottom toolbar (posts `.openVoicePanel`), which shows
//  the plugin settings as a sheet over the map.
//  Only the buttons take touches; empty space lets touches reach the map.
//

import SwiftUI

enum VoicePanelSide: String { case right, left }

struct VoicePTTOverlay: View {
    @ObservedObject var controller: VoiceController
    @AppStorage("voice.panelSide") private var sideRaw = VoicePanelSide.right.rawValue
    @State private var showPanel = false

    private var side: VoicePanelSide { VoicePanelSide(rawValue: sideRaw) ?? .right }

    var body: some View {
        HStack(spacing: 0) {
            if side == .right { Spacer(minLength: 0) }
            panel
                .padding(side == .right ? .trailing : .leading, 10)
            if side == .left { Spacer(minLength: 0) }
        }
        .frame(maxHeight: .infinity, alignment: .center)
        .offset(y: 40)   // a touch below centre, clear of the top toolbars
        .onReceive(NotificationCenter.default.publisher(for: .openVoicePanel)) { _ in
            showPanel = true
        }
        .sheet(isPresented: $showPanel) {
            NavigationView {
                VoicePluginSettingsView(controller: controller)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showPanel = false }
                        }
                    }
            }
        }
    }

    private var panel: some View {
        VStack(alignment: side == .right ? .trailing : .leading, spacing: 10) {
            ForEach(controller.activeSpeakers.prefix(2), id: \.self) { speaker in
                Label(speaker, systemImage: "waveform")
                    .font(.caption.bold())
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.green.opacity(0.85)))
                    .foregroundColor(.black)
                    .allowsHitTesting(false)
            }
            PTTSlotRow(controller: controller, slot: 1)
            PTTSlotRow(controller: controller, slot: 2)
        }
    }
}

private struct PTTSlotRow: View {
    @ObservedObject var controller: VoiceController
    let slot: Int
    @GestureState private var pressing = false

    var body: some View {
        // PTT 2 only appears once a second channel is picked (gear → Channels).
        if slot == 1 || controller.isSlot2Enabled {
            pttButton
        }
    }

    private var status: VoiceController.SlotStatus { controller.slots[slot - 1] }

    private var pttButton: some View {
        // Sharing PTT 1's channel or linked to it on the server, PTT 2 talks
        // on slot 1 (and lights button 1).
        // Linked still works (PTT 2 talks on PTT 1), so it keeps its colour
        // and gets a link badge; the same channel as PTT 1 is paused (grey).
        let linked = slot == 2 && controller.slotsLinked
        let shared = slot == 2 && controller.slotsShareAudio && !linked
        let ready = status.state == .connected && controller.slots[0].state == .connected && !shared
        let listenOnly = status.suppressed
        let tx = controller.transmittingSlot == slot
        let busy = controller.transmittingSlot != nil && !tx   // the other slot owns the mic
        return PTTButtonFace(
            slot: slot,
            channel: status.currentChannelId == nil ? nil : status.currentChannelName,
            ready: ready,
            transmitting: tx,
            listenOnly: listenOnly,
            linked: linked
        )
        .opacity(ready && !busy && !listenOnly ? 1 : 0.55)
        .contentShape(Circle())
        // @GestureState resets when the gesture ends OR is cancelled (sheet,
        // system gesture, view removed) — onEnded alone misses cancellation and
        // could leave the mic keyed.
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($pressing) { _, state, _ in state = true }
        )
        .onChange(of: pressing) { down in
            if down { controller.pttDown(slot: slot, source: .onScreen) }
            else { controller.pttUp(slot: slot, source: .onScreen) }
        }
        .onDisappear { controller.pttUp(slot: slot, source: .onScreen) }
        .accessibilityLabel("Push to talk \(slot), \(status.currentChannelId == nil ? "no channel" : status.currentChannelName)")
        .accessibilityHint("Press and hold to transmit on \(status.currentChannelName)")
    }
}

/// The face of one on-screen PTT button: its colour, PTT number and the
/// channel it's on (wrapped to two lines, shrunk to fit), plus a link badge
/// when PTT 2's channel is linked to PTT 1's on the server.
struct PTTButtonFace: View {
    let slot: Int
    let channel: String?
    let ready: Bool
    let transmitting: Bool
    let listenOnly: Bool
    var linked = false

    static let diameter: CGFloat = 76

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ZStack {
                Circle()
                    .fill(transmitting ? Color.red : (ready ? (slot == 1 ? Color.yellow : Color.cyan) : Color.gray))
                    .frame(width: Self.diameter, height: Self.diameter)
                    .shadow(radius: transmitting ? 10 : 4)
                VStack(spacing: 1) {
                    Image("XVoiceSpeakerMic")
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 18, height: 18)
                    Text(transmitting ? "TX \(slot)" : (listenOnly ? "LISTEN" : "PTT \(slot)"))
                        .font(.system(size: 11, weight: .heavy))
                    if let channel = channel, !channel.isEmpty {
                        Text(channel)
                            .font(.system(size: 9, weight: .semibold))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.75)
                            .truncationMode(.tail)
                            .frame(width: Self.diameter - 18)
                    }
                }
                .foregroundColor(.black)
            }
            if linked {
                Image(systemName: "link")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.blue))
                    .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                    .offset(x: 2, y: -2)
                    .accessibilityLabel("Linked to PTT 1's channel")
            }
        }
    }
}
