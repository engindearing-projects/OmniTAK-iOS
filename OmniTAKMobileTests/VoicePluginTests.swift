//
//  VoicePluginTests.swift
//  OmniTAKMobileTests
//
//  Pure-logic coverage for the X Voice plugin: Mumble varints, the hand-rolled
//  protobuf reader/writer, legacy voice packets, Opus packet sizing (10 ms
//  Android XV vs 20 ms frames), a real Opus encode/decode through Apple's
//  codec at both frame sizes, XV usernames, BLE PTT device matching and the
//  talk-permit tone tables.
//

import XCTest
import AVFoundation
import CoreBluetooth
import Combine
import Network
import SwiftUI
import PushToTalk
import CoreLocation
@testable import OmniTAK

final class VoicePluginTests: XCTestCase {

    // MARK: Mumble varint

    func testVarintRoundTrip() {
        let values: [UInt64] = [0, 1, 0x7F, 0x80, 0x3FFF, 0x4000, 0x1F_FFFF, 0x20_0000,
                                0x0FFF_FFFF, 0x1000_0000, 0xFFFF_FFFF, 0x1_0000_0000, UInt64.max >> 1]
        for v in values {
            let d = MumbleVarint.encode(v)
            var i = d.startIndex
            XCTAssertEqual(MumbleVarint.decode(d, &i), v, "value \(v)")
            XCTAssertEqual(i, d.endIndex, "consumed all bytes for \(v)")
        }
    }

    func testVarintEncodedLengths() {
        XCTAssertEqual(MumbleVarint.encode(0x7F).count, 1)
        XCTAssertEqual(MumbleVarint.encode(0x80).count, 2)
        XCTAssertEqual(MumbleVarint.encode(0x4000).count, 3)
        XCTAssertEqual(MumbleVarint.encode(0x20_0000).count, 4)
        XCTAssertEqual(MumbleVarint.encode(0x1000_0000).count, 5)
        XCTAssertEqual(MumbleVarint.encode(0x1_0000_0000).count, 9)
    }

    func testVarintTruncatedReturnsNil() {
        var i = 0
        XCTAssertNil(MumbleVarint.decode(Data([0x80]), &i))      // 2-byte form, 1 byte present
        i = 0
        XCTAssertNil(MumbleVarint.decode(Data(), &i))
    }

    func testVarintNegationPrefixCannotRecurse() {
        // One 0xF8 ("negated varint follows") is valid...
        var i = 0
        XCTAssertEqual(MumbleVarint.decode(Data([0xF8, 0x05]), &i), ~UInt64(5))
        // ...a run of them from a hostile server must be rejected, not recursed
        // into once per byte (that overflowed the stack).
        i = 0
        XCTAssertNil(MumbleVarint.decode(Data([0xF8, 0xF8, 0x05]), &i))
        i = 0
        XCTAssertNil(MumbleVarint.decode(Data(repeating: 0xF8, count: 200_000), &i))
    }

    // MARK: Protobuf

    func testProtoRoundTrip() {
        var w = MumbleProtoWriter()
        w.uint32(1, 60)
        w.string(3, "ALPHA-1---1e374fVS1")
        w.uint32(5, 35)
        w.bool(8, true)
        w.uint(9, 300)
        guard let f = MumbleProtoFields(w.data) else { return XCTFail("parse failed") }
        XCTAssertEqual(f.uint32(1), 60)
        XCTAssertEqual(f.string(3), "ALPHA-1---1e374fVS1")
        XCTAssertEqual(f.uint32(5), 35)
        XCTAssertEqual(f.bool(8), true)
        XCTAssertEqual(f.uint(9), 300)
        XCTAssertFalse(f.has(2))
    }

    func testProtoSkipsFixedFieldsAndRejectsGarbage() {
        // field 2 fixed64, field 3 fixed32, field 4 varint 7
        var d = Data([0x11]) + Data(repeating: 0xAB, count: 8)
        d += Data([0x1D]) + Data(repeating: 0xCD, count: 4)
        d += Data([0x20, 0x07])
        let f = MumbleProtoFields(d)
        XCTAssertNotNil(f)
        XCTAssertEqual(f?.uint(4), 7)
        XCTAssertNil(MumbleProtoFields(Data([0x0A, 0x05, 0x01])))   // length past end
    }

    func testProtoRejectsHugeDeclaredLength() {
        // Field 1, length-delimited, declared length 2^64-1: used to trap in
        // Int(len). Must be rejected as malformed.
        let huge = Data([0x0A]) + Data(repeating: 0xFF, count: 9) + Data([0x01])
        XCTAssertNil(MumbleProtoFields(huge))
        // 2^63 exactly (the smallest value that doesn't fit Int).
        let justOver = Data([0x0A]) + Data(repeating: 0x80, count: 9) + Data([0x01])
        XCTAssertNil(MumbleProtoFields(justOver))
    }

    // MARK: Voice packets

    func testVoicePacketEncodeLayout() {
        let opus = Data([1, 2, 3])
        let p = MumbleVoicePacket.encode(sequence: 2, opus: opus, terminator: false)
        XCTAssertEqual(p, Data([0x80, 0x02, 0x03, 1, 2, 3]))      // 4<<5, seq 2, len 3
        let t = MumbleVoicePacket.encode(sequence: 4, opus: Data(), terminator: true)
        XCTAssertEqual(t, Data([0x80, 0x04, 0xA0, 0x00]))          // len 0 | 0x2000 → 2-byte varint
    }

    func testVoicePacketDecodeInbound() {
        // server → client: header, session 72, seq 10, len 2, opus, + positional junk
        var p = Data([0x80]) + MumbleVarint.encode(72) + MumbleVarint.encode(10) + MumbleVarint.encode(2)
        p += Data([0xF8, 0xFF]) + Data([9, 9, 9, 9])
        let pkt = MumbleVoicePacket.decode(p)
        XCTAssertEqual(pkt?.session, 72)
        XCTAssertEqual(pkt?.sequence, 10)
        XCTAssertEqual(pkt?.opus, Data([0xF8, 0xFF]))
        XCTAssertEqual(pkt?.terminator, false)

        let term = Data([0x80]) + MumbleVarint.encode(72) + MumbleVarint.encode(11) + MumbleVarint.encode(0x2000)
        XCTAssertEqual(MumbleVoicePacket.decode(term)?.terminator, true)
        XCTAssertEqual(MumbleVoicePacket.decode(term)?.opus.count, 0)
    }

    func testVoicePacketRejectsNonOpusAndTruncated() {
        XCTAssertNil(MumbleVoicePacket.decode(Data([0x20, 0x01, 0x01, 0x01])))   // ping-type codec 1
        var short = Data([0x80]) + MumbleVarint.encode(1) + MumbleVarint.encode(1) + MumbleVarint.encode(10)
        short += Data([1, 2])
        XCTAssertNil(MumbleVoicePacket.decode(short))
        XCTAssertNil(MumbleVoicePacket.decode(Data()))
    }

    func testTxSequenceStepIsInTenMsUnits() {
        XCTAssertEqual(VoiceAudioEngine.frameSamples % 480, 0)
        XCTAssertEqual(VoiceAudioEngine.frameSamples / 480, 2, "20 ms frames advance the sequence by 2")
    }

    // MARK: Opus TOC sizing

    func testOpusSamplesFromToc() {
        func toc(config: UInt8, code: UInt8) -> UInt8 { config << 3 | code }
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 0, code: 0)])), 480)     // SILK 10 ms
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 1, code: 0)])), 960)     // SILK 20 ms
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 3, code: 0)])), 2880)    // SILK 60 ms
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 12, code: 0)])), 480)    // Hybrid 10 ms
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 13, code: 0)])), 960)    // Hybrid 20 ms
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 30, code: 0)])), 480)    // CELT 10 ms
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 31, code: 0)])), 960)    // CELT 20 ms
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 31, code: 1)])), 1920)   // 2 frames
        XCTAssertEqual(VoiceAudioEngine.opusSamples(Data([toc(config: 30, code: 3), 0x03])), 1440)  // 3 × 10 ms
        XCTAssertNil(VoiceAudioEngine.opusSamples(Data([toc(config: 31, code: 3)])))           // count byte missing
        XCTAssertNil(VoiceAudioEngine.opusSamples(Data([toc(config: 31, code: 3), 0x07])))     // 140 ms > 120 ms
        XCTAssertNil(VoiceAudioEngine.opusSamples(Data()))
    }

    // MARK: Apple Opus codec, both frame sizes

    private func opusFormat(_ samples: UInt32) -> AVAudioFormat {
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                               mBytesPerPacket: 0, mFramesPerPacket: samples, mBytesPerFrame: 0,
                                               mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &asbd)!
    }
    private let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

    /// Encode a 440 Hz tone at `samples` per packet; return the packets.
    private func encodeTone(samplesPerPacket n: UInt32, packets: Int) throws -> [Data] {
        let enc = try XCTUnwrap(AVAudioConverter(from: pcm, to: opusFormat(n)))
        var out: [Data] = []
        var phase = 0.0
        for _ in 0..<(packets + 4) {   // extra input for encoder lookahead
            let buf = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: n)!
            buf.frameLength = n
            for i in 0..<Int(n) { phase += 2 * .pi * 440 / 48_000; buf.floatChannelData![0][i] = Float(sin(phase)) * 0.5 }
            let comp = AVAudioCompressedBuffer(format: opusFormat(n), packetCapacity: 1, maximumPacketSize: 1500)
            var fed = false
            var err: NSError?
            _ = enc.convert(to: comp, error: &err) { _, st in
                if fed { st.pointee = .noDataNow; return nil }
                fed = true; st.pointee = .haveData; return buf
            }
            XCTAssertNil(err)
            if comp.packetCount > 0 { out.append(Data(bytes: comp.data, count: Int(comp.byteLength))) }
            if out.count == packets { break }
        }
        return out
    }

    /// Decode with a persistent per-stream decoder, as the app does per talker.
    private func decode(_ packet: Data, samples: Int, with dec: AVAudioConverter) throws -> AVAudioFrameCount {
        let fmt = opusFormat(UInt32(samples))
        let inBuf = AVAudioCompressedBuffer(format: fmt, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { inBuf.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        inBuf.byteLength = UInt32(packet.count)
        inBuf.packetCount = 1
        inBuf.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                         mDataByteSize: UInt32(packet.count))
        let out = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 5760)!
        var fed = false
        var err: NSError?
        _ = dec.convert(to: out, error: &err) { _, st in
            if fed { st.pointee = .noDataNow; return nil }
            fed = true; st.pointee = .haveData; return inBuf
        }
        XCTAssertNil(err, "decode error")
        return out.frameLength
    }

    func testOpusTwentyMsEncodeDecode() throws {
        let packets = try encodeTone(samplesPerPacket: 960, packets: 5)
        XCTAssertEqual(packets.count, 5)
        try assertStreamDecodes(packets, samples: 960)
    }

    /// The Android XV case: 10 ms packets must decode with a 480-sample decoder.
    func testOpusTenMsEncodeDecode() throws {
        let packets = try encodeTone(samplesPerPacket: 480, packets: 5)
        try XCTSkipIf(packets.isEmpty, "this Opus encoder doesn't produce 10 ms packets")
        try assertStreamDecodes(packets, samples: 480)
    }

    /// Every packet sizes correctly from its TOC and decodes through one
    /// decoder. Apple's decoder withholds 120 samples (2.5 ms) of the first
    /// packet of a stream; after that each packet yields its full size.
    private func assertStreamDecodes(_ packets: [Data], samples n: Int) throws {
        let dec = try XCTUnwrap(AVAudioConverter(from: opusFormat(UInt32(n)), to: pcm))
        for (i, p) in packets.enumerated() {
            XCTAssertEqual(VoiceAudioEngine.opusSamples(p), n)
            let got = Int(try decode(p, samples: n, with: dec))
            if i == 0 { XCTAssertGreaterThanOrEqual(got, n - 120, "first packet") }
            else { XCTAssertEqual(got, n, "packet \(i)") }
        }
    }

    // MARK: Identity

    func testUsernameFormat() {
        let u1 = MumbleClient.username(callsign: "ALPHA 1", deviceUid: "IOS-TEST", slot: 1)
        let u2 = MumbleClient.username(callsign: "ALPHA 1", deviceUid: "IOS-TEST", slot: 2)
        XCTAssertTrue(u1.hasPrefix("ALPHA_1---"))
        XCTAssertTrue(u1.hasSuffix("VS1"))
        XCTAssertTrue(u2.hasSuffix("VS2"))
        XCTAssertEqual(u1.count, "ALPHA_1---".count + 6 + 3)
        XCTAssertEqual(u1.dropLast(3), u2.dropLast(3), "same device hash for both slots")
        XCTAssertTrue(MumbleClient.username(callsign: "", deviceUid: "x").hasPrefix("ATAK---"))
        XCTAssertEqual(MumbleClient.displayName("FANTOM---d5e350VS1"), "FANTOM")
        XCTAssertEqual(MumbleClient.displayName("desktop-user"), "desktop-user")
    }

    // MARK: BLE PTT matching

    func testBlePttClassify() {
        XCTAssertEqual(BLEPTTManager.classify(name: "APTT-1234", services: []), .ainaV2)
        XCTAssertEqual(BLEPTTManager.classify(name: "B02PTT-xyz", services: []), .bt02)
        XCTAssertEqual(BLEPTTManager.classify(name: "Pryme BT-PTT-Z", services: []), .pryme)
        XCTAssertEqual(BLEPTTManager.classify(name: "PTT-Z", services: [CBUUID(string: "FFE0")]), .pryme)
        // FFE0 alone is a generic UART service: never a PTT button without the name.
        XCTAssertNil(BLEPTTManager.classify(name: nil, services: [CBUUID(string: "FFE0")]))
        XCTAssertNil(BLEPTTManager.classify(name: "HMSoft", services: [CBUUID(string: "FFE0")]))
        XCTAssertNil(BLEPTTManager.classify(name: "AirPods Pro", services: []))
    }

    // MARK: Tones

    func testPermitToneDurations() {
        func ms(_ t: TalkPermitTone) -> Int? { VoiceTones.permit(t).map(VoiceTones.durationMs) }
        XCTAssertNil(VoiceTones.permit(.none))
        XCTAssertEqual(ms(.astro25), 150)
        XCTAssertEqual(ms(.dmr), 160)
        XCTAssertEqual(ms(.nextel), 150)
        XCTAssertEqual(ms(.nextelAlt), 250)
        XCTAssertEqual(ms(.vertex), 100)
        XCTAssertEqual(VoiceTones.durationMs(VoiceTones.interruptChirp()), 120)
        XCTAssertEqual(VoiceTones.durationMs(VoiceTones.bonk()), 250)
        XCTAssertEqual(VoiceTones.durationMs(VoiceTones.deny()), 330)
    }

    func testTonesStayInRangeAndStartSilent() {
        for t in TalkPermitTone.allCases {
            guard let s = VoiceTones.permit(t) else { continue }
            XCTAssertLessThanOrEqual(s.map(abs).max() ?? 0, 0.86, "\(t) peak")
            XCTAssertEqual(s.first ?? 1, 0, accuracy: 0.01, "\(t) starts at zero (no click)")
        }
    }

    // MARK: BLE button decoding

    func testAinaDecodeEdges() {
        typealias K = BLEPTTManager.Kind
        var (ev, m) = BLEPTTManager.decodeButtons(kind: K.ainaV2, byte: 0x01, previousAinaMask: 0)
        XCTAssertEqual(ev, [.pttDown(slot: 1)])
        (ev, m) = BLEPTTManager.decodeButtons(kind: K.ainaV2, byte: 0x81, previousAinaMask: m)   // heartbeat bit only
        XCTAssertEqual(ev, [])
        (ev, m) = BLEPTTManager.decodeButtons(kind: K.ainaV2, byte: 0x05, previousAinaMask: m)   // + PTTS
        XCTAssertEqual(ev, [.pttDown(slot: 2)])
        (ev, m) = BLEPTTManager.decodeButtons(kind: K.ainaV2, byte: 0x00, previousAinaMask: m)   // both released
        XCTAssertEqual(ev, [.pttUp(slot: 1), .pttUp(slot: 2)])
        (ev, m) = BLEPTTManager.decodeButtons(kind: K.ainaV2, byte: 0x02, previousAinaMask: m)
        XCTAssertEqual(ev, [.emergency(down: true)])
        (ev, m) = BLEPTTManager.decodeButtons(kind: K.ainaV2, byte: 0x20, previousAinaMask: m)   // PTTE up, MFB (unmapped)
        XCTAssertEqual(ev, [.emergency(down: false)])
        XCTAssertEqual(m, 0x20)
    }

    func testPrymeAndBt02Decode() {
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .pryme, byte: 0x01, previousAinaMask: 0).0, [.pttDown(slot: 1)])
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .pryme, byte: 0x00, previousAinaMask: 0).0, [.pttUp(slot: 1)])
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .bt02, byte: 0x01, previousAinaMask: 0).0, [.pttDown(slot: 1)])
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .bt02, byte: 0x00, previousAinaMask: 0).0, [.pttUp(slot: 1)])
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .bt02, byte: 0x08, previousAinaMask: 0).0,
                       [.emergency(down: true), .emergency(down: false)])
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .bt02, byte: 0x03, previousAinaMask: 0).0, [.function(code: 0x03)])   // top button
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .bt02, byte: 0x02, previousAinaMask: 0).0, [.function(code: 0x02)])
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .bt02, byte: 0x04, previousAinaMask: 0).0, [.function(code: 0x04)])
        XCTAssertEqual(BLEPTTManager.decodeButtons(kind: .bt02, byte: 0x7F, previousAinaMask: 0).0, [])
    }

    // MARK: Emergency press/hold

    func testEmergencyShortPressFires() {
        var t = EmergencyPressTracker()
        let t0 = Date()
        t.press(at: t0)
        XCTAssertEqual(t.release(at: t0.addingTimeInterval(0.3)), .fire)
    }

    func testEmergencyPulseFires() {   // Inrico BT02: down+up at the same instant
        var t = EmergencyPressTracker()
        let t0 = Date()
        t.press(at: t0)
        XCTAssertEqual(t.release(at: t0), .fire)
    }

    func testEmergencyLongHoldCancelsAtThresholdOnce() {
        var t = EmergencyPressTracker()
        let t0 = Date()
        t.press(at: t0)
        XCTAssertEqual(t.thresholdReached(), .cancel)
        XCTAssertEqual(t.thresholdReached(), .none)
        XCTAssertEqual(t.release(at: t0.addingTimeInterval(3)), .none, "release after the threshold cancel does nothing")
    }

    func testEmergencyLateReleaseBeforeTimerCancels() {
        var t = EmergencyPressTracker()
        let t0 = Date()
        t.press(at: t0)
        XCTAssertEqual(t.release(at: t0.addingTimeInterval(1.2)), .cancel)
        XCTAssertEqual(t.thresholdReached(), .none, "a late timer after release does nothing")
    }

    func testEmergencyReleaseWithoutPressIgnored() {
        var t = EmergencyPressTracker()
        XCTAssertEqual(t.release(at: Date()), .none)
    }

    // MARK: TX timeout tones

    /// Only AINA's key reports press and release, so only AINA can hold to
    /// cancel. The Inrico BT02 key is a single pulse: the panel must not tell
    /// its user to hold it.
    func testEmergencyCancelHintOffersHoldOnlyForAina() {
        XCTAssertTrue(VoiceController.emergencyCancelHint(for: .ainaV2).contains("hold"))
        XCTAssertFalse(VoiceController.emergencyCancelHint(for: .bt02).contains("hold"))
        XCTAssertFalse(VoiceController.emergencyCancelHint(for: .pryme).contains("hold"))
        XCTAssertFalse(VoiceController.emergencyCancelHint(for: nil).contains("hold"))
    }

    /// The settings screen has one row per PTT button: the channel name once,
    /// with the connection state under it, and a status colour.
    func testChannelRowShowsTheChannelOnceWithItsState() {
        var s = VoiceController.SlotStatus()
        s.channels = [.init(id: 7, name: "Ops")]
        s.currentChannelId = 7
        s.state = .connected
        s.statusLine = "Connected · Ops · listen only"
        s.suppressed = true
        let r = VoiceChannelRow(slot: 1, status: s, slot2Enabled: false)
        XCTAssertEqual(r.label, "PTT 1")
        XCTAssertEqual(r.title, "Ops")
        XCTAssertEqual(r.detail, "Connected · listen only")
        XCTAssertEqual(r.tone, .warning)

        s.suppressed = false
        s.statusLine = "Connected · Ops"
        XCTAssertEqual(VoiceChannelRow(slot: 1, status: s, slot2Enabled: true).detail, "Connected")
        XCTAssertEqual(VoiceChannelRow(slot: 1, status: s, slot2Enabled: true).tone, .ok)

        s.state = .reconnecting
        s.statusLine = "Reconnecting in 5s"
        XCTAssertEqual(VoiceChannelRow(slot: 1, status: s, slot2Enabled: true).tone, .working)

        var failed = VoiceController.SlotStatus()
        failed.state = .noServer
        failed.statusLine = "No active TAK server"
        let f = VoiceChannelRow(slot: 1, status: failed, slot2Enabled: true)
        XCTAssertEqual(f.title, "No channel")
        XCTAssertEqual(f.detail, "No active TAK server")
        XCTAssertEqual(f.tone, .problem)
    }

    /// PTT 2 with no second channel says how to turn it on, whatever slot 2's
    /// leftover status is.
    func testChannelRowForAnUnusedPTT2SaysHowToPickOne() {
        var s = VoiceController.SlotStatus()
        s.statusLine = "Waiting for PTT 1"
        let r = VoiceChannelRow(slot: 2, status: s, slot2Enabled: false)
        XCTAssertEqual(r.label, "PTT 2")
        XCTAssertEqual(r.title, "Off")
        XCTAssertEqual(r.detail, "Tap to pick a second channel")
        XCTAssertEqual(r.tone, .off)
    }

    /// Renders the on-screen PTT buttons with short, long and linked channel
    /// names to an image, for a visual check (path printed in the log).
    @MainActor
    func testPTTButtonFacesRender() throws {
        let faces = HStack(spacing: 12) {
            PTTButtonFace(slot: 1, channel: "Lobby", ready: true, transmitting: false, listenOnly: false)
            PTTButtonFace(slot: 2, channel: "Texas TAK Team", ready: true, transmitting: false, listenOnly: false, linked: true)
            PTTButtonFace(slot: 1, channel: "Search and Rescue Command Net", ready: true, transmitting: false, listenOnly: false)
            PTTButtonFace(slot: 2, channel: "Ops", ready: true, transmitting: true, listenOnly: false)
            PTTButtonFace(slot: 1, channel: nil, ready: false, transmitting: false, listenOnly: false)
        }
        .padding(12)
        .background(Color(white: 0.35))
        let r = ImageRenderer(content: faces)
        r.scale = 3
        let png = try XCTUnwrap(r.uiImage?.pngData())
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ptt-button-faces.png")
        try png.write(to: url)
        print("PTT_FACES_PNG=\(url.path)")
    }

    // MARK: Where X Voice shows up (Add Shortcut, tools grid, map long-press)

    /// X Voice opens a panel and does nothing to the map, so the Add Shortcut
    /// palette lists it under "More Tools", not "Map Tools".
    func testXVoiceIsAMoreToolsShortcutNotAMapTool() {
        XCTAssertFalse(BarItem.mapCommands.contains { $0.id == "cmd.voice" })
        XCTAssertTrue(BarItem.toolShortcuts.contains { $0.id == "cmd.voice" })
        XCTAssertNotNil(BarItem.item(for: "cmd.voice"),
                        "a saved toolbar that has X Voice still finds it")
    }

    /// The full tools grid has an X Voice tile that follows the plugin's
    /// Settings → Plugins toggle, like every other tile: enabled while the
    /// plugin is on, greyed out (or hidden by "Show disabled tools") while off.
    func testTheToolsGridHasAnXVoiceTileThatFollowsThePluginToggle() throws {
        let settings = PluginSettingsManager.shared
        let pluginId = "com.atakmap.android.xv.plugin"
        let was = settings.isRegisteredPluginEnabled(pluginId)
        defer { settings.setRegisteredPlugin(pluginId, enabled: was) }

        let tile = try XCTUnwrap(ATAKTool.allTools.first { $0.id == "voice" })
        XCTAssertEqual(tile.iconName, "asset:XVoiceSpeakerMic")

        XCTAssertEqual(tile.enabledID, pluginId, "the tile follows the X Voice plugin's toggle")
        settings.setRegisteredPlugin(pluginId, enabled: true)
        XCTAssertTrue(settings.isToolEnabled(tile.enabledID))
        settings.setRegisteredPlugin(pluginId, enabled: false)
        XCTAssertFalse(settings.isToolEnabled(tile.enabledID))
    }

    /// The map long-press menu offers X Voice only while the plugin is on,
    /// and choosing it opens the voice panel.
    func testTheLongPressMenuOffersXVoiceOnlyWhileItIsOn() throws {
        let settings = PluginSettingsManager.shared
        let host = AppPluginHost.shared
        let testOwner = "test.xvoice.radial"
        // Register the plugin's item the way VoicePlugin.activate does, under
        // a test owner so the real plugin's hooks are left alone.
        host.currentlyActivating = testOwner
        host.registerRadialAction(VoicePlugin.radialItem) { _ in
            NotificationCenter.default.post(name: .openVoicePanel, object: nil)
        }
        host.currentlyActivating = nil
        defer { host.removeHooks(for: testOwner) }

        // The entry is gated by its owning plugin's Settings → Plugins toggle.
        let owner = try XCTUnwrap(VoicePlugin.radialItem.action.pluginToolID)
        let was = settings.isRegisteredPluginEnabled(owner)
        defer {
            settings.setRegisteredPlugin(owner, enabled: was)
            if owner == testOwner { UserDefaults.standard.removeObject(forKey: "plugin_enabled_" + testOwner) }
        }
        let menu = RadialMenuConfiguration(items: [VoicePlugin.radialItem])

        settings.setRegisteredPlugin(owner, enabled: true)
        XCTAssertEqual(menu.filteringDisabledPlugins().items.count, 1, "offered while on")
        settings.setRegisteredPlugin(owner, enabled: false)
        XCTAssertEqual(menu.filteringDisabledPlugins().items.count, 0, "not offered while off")

        let opened = expectation(forNotification: .openVoicePanel, object: nil)
        XCTAssertTrue(host.fireRadialAction(identifier: VoicePlugin.radialItem.action.identifier,
                                            at: CLLocationCoordinate2D(latitude: 0, longitude: 0)))
        wait(for: [opened], timeout: 1)
    }

    // MARK: XV presence (<__xv> on the self position report)

    /// The same shape Android's XvCotPublisher sends and XvCotListener reads:
    /// ver, uid, caps, server, mumbleSession, callsign, and <channels><ch/>.
    func testPresenceDetailMatchesAndroidXVoice() {
        let xml = VoiceController.presenceDetail(
            version: "ios-0.2.0", uid: "ANDROID-abc", server: "tak.example.org", session: 178,
            callsign: "ALPHA-1 <&>",
            channels: [.init(id: 0, name: "Lobby"), .init(id: 30, name: "Texas \"TAK\" Team")])
        XCTAssertEqual(xml,
            "<__xv ver=\"ios-0.2.0\" uid=\"ANDROID-abc\" caps=\"\" server=\"tak.example.org\" mumbleSession=\"178\" callsign=\"ALPHA-1 &lt;&amp;&gt;\">"
            + "<channels><ch name=\"Lobby\" id=\"0\"/><ch name=\"Texas &quot;TAK&quot; Team\" id=\"30\"/></channels></__xv>")
        XCTAssertFalse(xml.contains("direct-call"), "iOS can't take XV private calls, so it must not offer them")
        XCTAssertEqual(VoiceController.presenceDetail(version: "v", uid: "u", server: nil, session: nil,
                                                      callsign: "", channels: []),
                       "<__xv ver=\"v\" uid=\"u\" caps=\"\"/>")
    }

    func testThePositionReportCarriesAPluginDetailOnlyWhileSet() {
        let svc = PositionBroadcastService.shared
        defer { svc.setAdditionalSelfDetail(name: "__xv", xml: nil) }
        let loc = CLLocation(latitude: 30, longitude: -97)
        svc.setAdditionalSelfDetail(name: "__xv", xml: "<__xv ver=\"t\" uid=\"u\" caps=\"\" mumbleSession=\"5\"/>")
        XCTAssertTrue(svc.generateSelfSACoT(location: loc).contains("<__xv ver=\"t\" uid=\"u\" caps=\"\" mumbleSession=\"5\"/>"))
        svc.setAdditionalSelfDetail(name: "__xv", xml: nil)
        XCTAssertFalse(svc.generateSelfSACoT(location: loc).contains("__xv"))
    }

    /// The presence detail is set on the main thread while the position
    /// timer's queue builds a report every second. Run both at once: under
    /// the thread sanitizer, or with enough rounds, an unguarded dictionary
    /// crashes here.
    func testAPluginDetailCanChangeWhileAPositionReportIsBuilt() {
        let svc = PositionBroadcastService.shared
        defer { svc.setAdditionalSelfDetail(name: "__xv", xml: nil) }
        let loc = CLLocation(latitude: 30, longitude: -97)
        let done = expectation(description: "reports built")
        DispatchQueue.global().async {
            for _ in 0..<2000 {
                let xml = svc.generateSelfSACoT(location: loc)
                XCTAssertTrue(xml.contains("<color "), "the report is whole")
            }
            done.fulfill()
        }
        for i in 0..<2000 {
            svc.setAdditionalSelfDetail(name: "__xv", xml: i % 2 == 0 ? "<__xv ver=\"t\" uid=\"u\(i)\" caps=\"\"/>" : nil)
        }
        wait(for: [done], timeout: 30)
    }

    func testVoiceOffCarriesNoPresence() {
        let bridge = FakeVoiceBridge()
        let controller = VoiceController(bridge: bridge)
        controller.start()   // no server: never connects
        controller.stop()
        XCTAssertTrue(bridge.presence.allSatisfy { $0 == nil }, "no __xv without a live voice session")
    }

    // MARK: Channel swap (TAK-XVoice ChannelSwap)

    func testSwapStartsOnlyWithTwoLiveChannelsAndNobodyTalking() {
        func decide(c1: Bool = true, ch1: UInt32? = 1, e2: Bool = true, c2: Bool = true,
                    ch2: UInt32? = 2, tx: Bool = false, inFlight: Bool = false) -> VoiceController.SwapRefusal? {
            switch VoiceController.decideSwap(slot1Connected: c1, ch1: ch1, slot2Enabled: e2, slot2Connected: c2,
                                              ch2: ch2, transmitting: tx, swapInFlight: inFlight) {
            case .success(let plan):
                XCTAssertEqual(plan, VoiceController.SwapPlan(ch1From: ch1!, ch2From: ch2!))
                return nil
            case .failure(let e): return e.reason
            }
        }
        XCTAssertNil(decide())
        XCTAssertEqual(decide(inFlight: true), .swapInProgress)
        XCTAssertEqual(decide(tx: true), .transmitting)
        XCTAssertEqual(decide(c1: false), .notConnected)
        XCTAssertEqual(decide(e2: false), .noChannel2)
        XCTAssertEqual(decide(c2: false), .channel2NotJoined)
        XCTAssertEqual(decide(ch2: nil), .channel2NotJoined)
        XCTAssertEqual(decide(ch2: 1), .sameChannel)
    }

    /// Only a full swap counts before the deadline; after it, a half swap
    /// is rolled back rather than leaving both sessions in one channel.
    func testSwapResolvesOrRollsBackAHalfSwap() {
        let plan = VoiceController.SwapPlan(ch1From: 1, ch2From: 2)
        typealias R = VoiceController.SwapResolution
        XCTAssertEqual(VoiceController.resolveSwap(plan, observed1: 2, observed2: 1, timedOut: false), R.done)
        XCTAssertEqual(VoiceController.resolveSwap(plan, observed1: 2, observed2: 2, timedOut: false), R.wait)
        XCTAssertEqual(VoiceController.resolveSwap(plan, observed1: 2, observed2: 2, timedOut: true),
                       R.rollBack(slot: 1, to: 1))
        XCTAssertEqual(VoiceController.resolveSwap(plan, observed1: 1, observed2: 1, timedOut: true),
                       R.rollBack(slot: 2, to: 2))
        XCTAssertEqual(VoiceController.resolveSwap(plan, observed1: 1, observed2: 2, timedOut: true), R.nothingMoved)
    }

    func testSwapIsRefusedWithAReasonWhenVoiceIsOff() {
        let controller = VoiceController(bridge: nil)
        XCTAssertFalse(controller.canSwapChannels)
        controller.swapChannels()
        XCTAssertEqual(controller.notice, VoiceController.SwapRefusal.notConnected.message)
        XCTAssertFalse(controller.swapInFlight)
    }

    // MARK: Server-side channel links and admin moves (TAK-XVoice PR 151)

    func testLinkGraphFollowsFullListsDeltasAndRemovals() {
        var g = ChannelLinkGraph()
        XCTAssertTrue(g.apply(channel: 1, links: [2], linksAdd: [], linksRemove: []))
        XCTAssertTrue(g.shareAudio(1, 2))
        XCTAssertTrue(g.shareAudio(2, 1), "links are symmetric")
        XCTAssertFalse(g.apply(channel: 1, links: [], linksAdd: [], linksRemove: []),
                       "a ChannelState without link fields (a rename) leaves links alone")
        g.apply(channel: 2, links: [], linksAdd: [3], linksRemove: [])
        XCTAssertTrue(g.shareAudio(1, 3), "links carry audio transitively, as Murmur does")
        g.apply(channel: 1, links: [4], linksAdd: [], linksRemove: [])
        XCTAssertFalse(g.shareAudio(1, 2), "a full list replaces the channel's links")
        XCTAssertTrue(g.shareAudio(1, 4))
        g.apply(channel: 2, links: [], linksAdd: [], linksRemove: [3])
        XCTAssertFalse(g.shareAudio(2, 3))
        XCTAssertTrue(g.remove(channel: 4))
        XCTAssertFalse(g.shareAudio(1, 4))
        XCTAssertTrue(g.shareAudio(5, 5), "the same channel always shares audio")
        XCTAssertFalse(g.shareAudio(nil, 5), "a slot in no channel shares nothing")
    }

    func testRepeatedLinkFieldsParseUnpackedAndPacked() {
        // ChannelState: channel_id 1 = 7, links 4 = [2, 300] unpacked, links_add 6 = [5, 6] packed.
        let msg = Data([0x08, 7, 0x20, 2, 0x20, 0xAC, 0x02, 0x32, 2, 5, 6])
        let f = MumbleProtoFields(msg)
        XCTAssertEqual(f?.uint32(1), 7)
        XCTAssertEqual(f?.uint32s(4), [2, 300])
        XCTAssertEqual(f?.uint32s(6), [5, 6])
        XCTAssertEqual(f?.uint32s(7), [])
    }

    /// Linked or shared channels: slot 2's copy of each talker isn't played.
    /// Our own voice coming back on our other session is never played (the
    /// "heard myself" full-duplex echo with linked channels).
    func testPlaybackDropsSharedCopiesAndOurOwnOtherSession() {
        let sessions: [Int: UInt32] = [1: 10, 2: 20]
        XCTAssertTrue(VoiceController.dropsPlayback(slot: 2, session: 99, slotsShareAudio: true, sessionBySlot: sessions))
        XCTAssertFalse(VoiceController.dropsPlayback(slot: 1, session: 99, slotsShareAudio: true, sessionBySlot: sessions))
        XCTAssertFalse(VoiceController.dropsPlayback(slot: 2, session: 99, slotsShareAudio: false, sessionBySlot: sessions))
        XCTAssertTrue(VoiceController.dropsPlayback(slot: 2, session: 10, slotsShareAudio: false, sessionBySlot: sessions),
                      "slot 1's own voice heard on slot 2")
        XCTAssertTrue(VoiceController.dropsPlayback(slot: 1, session: 20, slotsShareAudio: false, sessionBySlot: sessions),
                      "slot 2's own voice heard on slot 1")
        XCTAssertFalse(VoiceController.dropsPlayback(slot: 1, session: 20, slotsShareAudio: false, sessionBySlot: [1: 10]))
    }

    /// Voice starts only in an active app. A background launch (iOS
    /// restoring the Talk channel after the app was closed, a location or
    /// Bluetooth event) keeps voice off, and the restored Talk channel is left.
    func testVoiceAndTheRestoredTalkChannelWaitForOmniTAKToBeOpened() {
        XCTAssertTrue(VoiceController.startsVoiceNow(appState: .active))
        XCTAssertFalse(VoiceController.startsVoiceNow(appState: .inactive),
                       "a launch that is still inactive waits to become active")
        XCTAssertFalse(VoiceController.startsVoiceNow(appState: .background))
        XCTAssertTrue(NativePTTManager.keepsRestoredChannel(appState: .inactive))
        XCTAssertFalse(NativePTTManager.keepsRestoredChannel(appState: .background))
    }

    /// A normal launch is inactive while it finishes, then becomes active.
    func testANormalLaunchStartsVoiceWhenOmniTAKBecomesActive() {
        let bridge = FakeVoiceBridge()   // the controller holds it weakly
        let controller = VoiceController(bridge: bridge)
        controller.startWhenInForeground(appState: .inactive)
        XCTAssertEqual(controller.slots[0].state, .off)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(controller.slots[0].state, .noServer, "voice starts once OmniTAK is active")

        let second = VoiceController(bridge: bridge)
        second.startWhenInForeground(appState: .active)
        XCTAssertFalse(second.startWhenActive)
        XCTAssertEqual(second.slots[0].state, .noServer, "switching the plugin on in an open app starts voice at once")
        withExtendedLifetime(bridge) {}
    }

    func testABackgroundLaunchStartsVoiceOnlyOnceOmniTAKIsOpened() {
        let bridge = FakeVoiceBridge()   // the controller holds it weakly
        let controller = VoiceController(bridge: bridge)
        controller.startWhenInForeground(appState: .background)
        XCTAssertTrue(controller.startWhenActive)
        XCTAssertEqual(controller.slots[0].state, .off, "nothing starts in the background")

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(controller.startWhenActive)
        XCTAssertEqual(controller.slots[0].state, .noServer, "opening OmniTAK starts voice")
        withExtendedLifetime(bridge) {}
    }

    func testQuittingOmniTAKCancelsAVoiceStartThatWasWaiting() {
        let controller = VoiceController(bridge: FakeVoiceBridge())
        controller.startWhenInForeground(appState: .background)
        NotificationCenter.default.post(name: UIApplication.willTerminateNotification, object: nil)
        XCTAssertFalse(controller.startWhenActive)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(controller.slots[0].state, .off)
    }

    /// The panel's emergency row follows the host beacon, so an alert
    /// cancelled on the Emergency screen no longer shows as active.
    func testControllerFollowsTheHostEmergencyState() {
        let bridge = FakeVoiceBridge()
        let controller = VoiceController(bridge: bridge)
        XCTAssertFalse(controller.emergencyActive)
        bridge.emergency.send(true)
        XCTAssertTrue(controller.emergencyActive)
        bridge.emergency.send(false)
        XCTAssertFalse(controller.emergencyActive)
        XCTAssertNil(controller.notice, "no leftover emergency text")
    }

    /// A failed join of the system Talk channel tells the operator why
    /// instead of leaving PTT silently broken.
    func testJoinFailureNoticeNamesAnotherAppHoldingTheTalkChannel() {
        // The error a device logged: "PTT join request failed because Error
        // Domain=com.apple.pushtotalk.channel Code=2".
        let logged = NSError(domain: "com.apple.pushtotalk.channel", code: 2)
        XCTAssertEqual(PTChannelError.Code.channelLimitReached.rawValue, 2)
        XCTAssertTrue(NativePTTManager.joinFailureNotice(for: logged).contains("Another push-to-talk app"))
        XCTAssertTrue(NativePTTManager.joinFailureNotice(for: PTChannelError(.channelLimitReached))
            .contains("Another push-to-talk app"))

        let other = NativePTTManager.joinFailureNotice(for: PTChannelError(.unknown))
        XCTAssertFalse(other.contains("Another push-to-talk app"))
        XCTAssertTrue(other.contains("try again"))
    }

    func testTimeoutTones() {
        XCTAssertEqual(VoiceTones.durationMs(VoiceTones.timeoutWarning()), 190)
        XCTAssertEqual(VoiceTones.durationMs(VoiceTones.timeoutCutoff()), 1200)
        XCTAssertLessThanOrEqual(VoiceTones.timeoutCutoff().map(abs).max() ?? 0, 0.81)
    }

    func testStatusChirps() {
        XCTAssertEqual(VoiceTones.durationMs(VoiceTones.joinChirp()), 120)
        XCTAssertEqual(VoiceTones.durationMs(VoiceTones.leaveChirp()), 120)
        XCTAssertLessThanOrEqual(VoiceTones.joinChirp().map(abs).max() ?? 0, 0.36)
        XCTAssertEqual(VoiceTones.durationMs(VoiceTones.voiceLost()), 190)
    }

    func testAinaClassifiedByService() {
        XCTAssertEqual(BLEPTTManager.classify(name: "Unnamed",
                       services: [CBUUID(string: "127FACE1-CB21-11E5-93D0-0002A5D5C51B")]), .ainaV2)
    }

    func testGainAndSoftLimiter() {
        var x: [Float] = [0.1, -0.2, 0.5, -0.5, 0.95]
        VoiceAudioEngine.applyGain(&x, 2)
        XCTAssertEqual(x[0], 0.2, accuracy: 1e-6)
        XCTAssertEqual(x[1], -0.4, accuracy: 1e-6)
        XCTAssertGreaterThan(x[2], 0.9)                 // 1.0 → soft knee
        XCTAssertLessThan(x[2], 1.0)
        XCTAssertEqual(x[3], -x[2], accuracy: 1e-6)     // symmetric
        XCTAssertLessThanOrEqual(abs(x[4]), 1.0)        // never clips past full scale
        var y: [Float] = [0.3]
        VoiceAudioEngine.applyGain(&y, 1)
        XCTAssertEqual(y[0], 0.3)
    }
}

/// A host that only reports emergency state; the transport is never used.
private final class FakeVoiceBridge: VoiceHostBridge {
    let emergency = CurrentValueSubject<Bool, Never>(false)
    func makeServerTLSConnection(host: String, port: UInt16) -> NWConnection? { nil }
    func activeServerHost() -> String? { nil }
    func selfCallsign() -> String { "TEST" }
    func selfUid() -> String { "test-uid" }
    func setEmergency(active: Bool, reason: String) { emergency.send(active) }
    func isEmergencyActive() -> Bool { emergency.value }
    func emergencyActiveUpdates() -> AnyPublisher<Bool, Never> { emergency.eraseToAnyPublisher() }
    func emergencyScreen() -> AnyView { AnyView(EmptyView()) }
    var presence: [String?] = []
    func setSelfPresenceDetail(_ xml: String?) { presence.append(xml) }
}

// MARK: - Mic mode picker

final class MicModePickerTests: XCTestCase {

    private final class FakeAudio: MicModeAudio {
        var log: [String] = []
        var failure: Error?
        func start() throws { log.append("start"); if let f = failure { throw f } }
        func stop(releaseSession: Bool) { log.append(releaseSession ? "stop+release" : "stop") }
    }

    private func wait(_ seconds: TimeInterval) {
        let e = expectation(description: "wait")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { e.fulfill() }
        wait(for: [e], timeout: seconds + 2)
    }

    private func picker(_ audio: FakeAudio, timeout: TimeInterval = 60) -> MicModePicker {
        MicModePicker(audio: audio, present: { audio.log.append("present") }, settle: 0.05, timeout: timeout)
    }

    func testMicRunsBeforeThePanelAndStopsWhenTheAppIsActiveAgain() {
        let audio = FakeAudio()
        let p = picker(audio)
        p.open(audioInUse: false) { XCTFail("\($0)") }
        wait(0.2)
        XCTAssertEqual(audio.log, ["start", "present"])
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        wait(0.1)
        XCTAssertEqual(audio.log, ["start", "present", "stop+release"])
        XCTAssertFalse(p.isOpen)
    }

    func testAudioAlreadyInUseOnlyShowsThePanel() {
        let audio = FakeAudio()
        picker(audio).open(audioInUse: true) { XCTFail("\($0)") }
        XCTAssertEqual(audio.log, ["present"])
    }

    func testClosingBeforeThePanelShowsCancelsIt() {
        let audio = FakeAudio()
        let p = picker(audio)
        p.open(audioInUse: false) { XCTFail("\($0)") }
        p.close(releaseSession: false)
        wait(0.2)
        XCTAssertEqual(audio.log, ["start", "stop"])
    }

    func testStartFailureIsReportedAndCleanedUp() {
        let audio = FakeAudio()
        audio.failure = NSError(domain: "test", code: 1)
        var failures = 0
        picker(audio).open(audioInUse: false) { _ in failures += 1 }
        wait(0.2)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(audio.log, ["start", "stop+release"])
    }

    func testMicIsTurnedOffAfterTheTimeout() {
        let audio = FakeAudio()
        let p = picker(audio, timeout: 0.1)
        p.open(audioInUse: false) { XCTFail("\($0)") }
        wait(0.3)
        XCTAssertEqual(audio.log, ["start", "present", "stop+release"])
        XCTAssertFalse(p.isOpen)
    }
}
