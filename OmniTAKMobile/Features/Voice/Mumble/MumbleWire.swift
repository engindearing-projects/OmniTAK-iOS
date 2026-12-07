//
//  MumbleWire.swift
//  OmniTAKMobile
//
//  Minimal hand-rolled wire helpers for the Mumble control protocol: a tiny
//  protobuf encoder/decoder (only varint, length-delimited and fixed64 — all
//  the field kinds the handful of messages we use need) plus Mumble's own
//  varint used inside voice packets. Hand-rolled to avoid adding a protobuf
//  package dependency for ~10 small messages.
//

import Foundation

// MARK: - Protobuf encoding

struct MumbleProtoWriter {
    private(set) var data = Data()

    private mutating func rawVarint(_ v: UInt64) {
        var v = v
        while v >= 0x80 { data.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }
        data.append(UInt8(v))
    }
    private mutating func key(_ field: Int, _ wire: Int) { rawVarint(UInt64(field << 3 | wire)) }

    mutating func uint(_ field: Int, _ v: UInt64) { key(field, 0); rawVarint(v) }
    mutating func uint32(_ field: Int, _ v: UInt32) { uint(field, UInt64(v)) }
    mutating func bool(_ field: Int, _ v: Bool) { uint(field, v ? 1 : 0) }
    mutating func bytes(_ field: Int, _ v: Data) { key(field, 2); rawVarint(UInt64(v.count)); data.append(v) }
    mutating func string(_ field: Int, _ v: String) { bytes(field, Data(v.utf8)) }
}

// MARK: - Protobuf decoding

/// Decoded protobuf fields: field number -> values in order of appearance.
struct MumbleProtoFields {
    enum Value { case varint(UInt64), bytes(Data), fixed64(UInt64), fixed32(UInt32) }
    private(set) var values: [Int: [Value]] = [:]

    init?(_ data: Data) {
        var i = data.startIndex
        func varint() -> UInt64? {
            var result: UInt64 = 0, shift: UInt64 = 0
            while i < data.endIndex {
                let b = data[i]; i += 1
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return result }
                shift += 7
                if shift > 63 { return nil }
            }
            return nil
        }
        while i < data.endIndex {
            guard let k = varint() else { return nil }
            let field = Int(k >> 3)
            switch k & 7 {
            case 0:
                guard let v = varint() else { return nil }
                values[field, default: []].append(.varint(v))
            case 1:
                guard data.endIndex - i >= 8 else { return nil }
                var v: UInt64 = 0
                for n in 0..<8 { v |= UInt64(data[i + n]) << (8 * UInt64(n)) }
                i += 8; values[field, default: []].append(.fixed64(v))
            case 2:
                // Compare as UInt64 first: a declared length ≥ 2^63 would trap
                // in Int(len) (untrusted server input).
                guard let len = varint(), len <= UInt64(data.endIndex - i) else { return nil }
                let n = Int(len)
                values[field, default: []].append(.bytes(data.subdata(in: i..<i + n)))
                i += n
            case 5:
                guard data.endIndex - i >= 4 else { return nil }
                var v: UInt32 = 0
                for n in 0..<4 { v |= UInt32(data[i + n]) << (8 * UInt32(n)) }
                i += 4; values[field, default: []].append(.fixed32(v))
            default:
                return nil
            }
        }
    }

    func uint(_ field: Int) -> UInt64? {
        if case .varint(let v)? = values[field]?.last { return v }
        return nil
    }
    func uint32(_ field: Int) -> UInt32? { uint(field).map { UInt32(truncatingIfNeeded: $0) } }
    func bool(_ field: Int) -> Bool? { uint(field).map { $0 != 0 } }
    func bytes(_ field: Int) -> Data? {
        if case .bytes(let d)? = values[field]?.last { return d }
        return nil
    }
    func string(_ field: Int) -> String? { bytes(field).flatMap { String(data: $0, encoding: .utf8) } }
    func has(_ field: Int) -> Bool { values[field] != nil }

    /// Every value of a repeated uint32 field, unpacked (one varint per
    /// entry, as Murmur sends them) or packed (one length-delimited run).
    func uint32s(_ field: Int) -> [UInt32] {
        var out: [UInt32] = []
        for v in values[field] ?? [] {
            switch v {
            case .varint(let x): out.append(UInt32(truncatingIfNeeded: x))
            case .bytes(let d):
                var i = d.startIndex, x: UInt64 = 0, shift: UInt64 = 0
                while i < d.endIndex {
                    let b = d[i]; i += 1
                    x |= UInt64(b & 0x7F) << shift
                    if b & 0x80 == 0 { out.append(UInt32(truncatingIfNeeded: x)); x = 0; shift = 0 }
                    else { shift += 7; if shift > 63 { return out } }
                }
            default: break
            }
        }
        return out
    }
}

// MARK: - Server-side channel links

/// Channel links as one Mumble session sees them (TAK-XVoice ChannelLinkGraph).
///
/// Murmur forwards speech across channel links, transitively: a talker in A
/// is heard in every channel reachable from A. X Voice runs one session per
/// slot, so when PTT 1's and PTT 2's channels are linked, both sessions get
/// every transmission, including our own from the other session. Callers use
/// `shareAudio` to treat that pair like one shared channel.
///
/// Fed from ChannelState (links 4, links_add 6, links_remove 7) and
/// ChannelRemove. Murmur sends the full `links` list on the initial sync and
/// deltas afterwards; a ChannelState with none of the three leaves links
/// alone. Links are symmetric, so both directions are recorded.
struct ChannelLinkGraph: Equatable {
    private(set) var adjacency: [UInt32: Set<UInt32>] = [:]

    /// Returns true when the links changed.
    @discardableResult
    mutating func apply(channel: UInt32, links: [UInt32], linksAdd: [UInt32], linksRemove: [UInt32]) -> Bool {
        let before = adjacency
        if !links.isEmpty {
            for old in adjacency[channel] ?? [] { unlink(channel, old) }
            for l in links { link(channel, l) }
        }
        for l in linksAdd { link(channel, l) }
        for l in linksRemove { unlink(channel, l) }
        return adjacency != before
    }

    @discardableResult
    mutating func remove(channel: UInt32) -> Bool {
        guard let peers = adjacency.removeValue(forKey: channel) else { return false }
        for p in peers { adjacency[p]?.remove(channel); if adjacency[p]?.isEmpty == true { adjacency[p] = nil } }
        return true
    }

    /// True when audio in `a` is heard in `b`: the same channel, or linked
    /// directly or through other links.
    func shareAudio(_ a: UInt32?, _ b: UInt32?) -> Bool {
        guard let a = a, let b = b else { return false }
        if a == b { return true }
        var seen: Set<UInt32> = [a], queue = [a]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            for n in adjacency[next] ?? [] {
                if n == b { return true }
                if seen.insert(n).inserted { queue.append(n) }
            }
        }
        return false
    }

    private mutating func link(_ a: UInt32, _ b: UInt32) {
        guard a != b else { return }
        adjacency[a, default: []].insert(b)
        adjacency[b, default: []].insert(a)
    }

    private mutating func unlink(_ a: UInt32, _ b: UInt32) {
        adjacency[a]?.remove(b); if adjacency[a]?.isEmpty == true { adjacency[a] = nil }
        adjacency[b]?.remove(a); if adjacency[b]?.isEmpty == true { adjacency[b] = nil }
    }
}

// MARK: - Mumble varint (used inside legacy voice packets)

enum MumbleVarint {
    static func encode(_ value: UInt64) -> Data {
        let v = value
        if v < 0x80 { return Data([UInt8(v)]) }
        if v < 0x4000 { return Data([UInt8(0x80 | (v >> 8)), UInt8(v & 0xFF)]) }
        if v < 0x20_0000 { return Data([UInt8(0xC0 | (v >> 16)), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]) }
        if v < 0x1000_0000 {
            return Data([UInt8(0xE0 | (v >> 24)), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }
        if v <= 0xFFFF_FFFF {
            return Data([0xF0, UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }
        var d = Data([0xF4])
        for s in stride(from: 56, through: 0, by: -8) { d.append(UInt8((v >> UInt64(s)) & 0xFF)) }
        return d
    }

    /// Decode at `index`, advancing it. Returns nil on truncation.
    static func decode(_ d: Data, _ index: inout Int) -> UInt64? {
        decode(d, &index, allowNegation: true)
    }

    /// `allowNegation`: the 0xF8 prefix ("negated varint follows") may appear
    /// once. Without the limit a packet of repeated 0xF8 bytes recursed once
    /// per byte and overflowed the stack (untrusted server input).
    private static func decode(_ d: Data, _ index: inout Int, allowNegation: Bool) -> UInt64? {
        func byte() -> UInt64? {
            guard index < d.endIndex else { return nil }
            defer { index += 1 }
            return UInt64(d[index])
        }
        guard let b0 = byte() else { return nil }
        if b0 & 0x80 == 0 { return b0 }
        if b0 & 0xC0 == 0x80 { guard let b1 = byte() else { return nil }; return (b0 & 0x3F) << 8 | b1 }
        if b0 & 0xE0 == 0xC0 {
            guard let b1 = byte(), let b2 = byte() else { return nil }
            return (b0 & 0x1F) << 16 | b1 << 8 | b2
        }
        if b0 & 0xF0 == 0xE0 {
            guard let b1 = byte(), let b2 = byte(), let b3 = byte() else { return nil }
            return (b0 & 0x0F) << 24 | b1 << 16 | b2 << 8 | b3
        }
        switch b0 & 0xFC {
        case 0xF0:
            var v: UInt64 = 0
            for _ in 0..<4 { guard let b = byte() else { return nil }; v = v << 8 | b }
            return v
        case 0xF4:
            var v: UInt64 = 0
            for _ in 0..<8 { guard let b = byte() else { return nil }; v = v << 8 | b }
            return v
        case 0xF8:
            guard allowNegation, let inner = decode(d, &index, allowNegation: false) else { return nil }
            return ~inner
        case 0xFC:
            return ~(b0 & 0x03)
        default:
            return nil
        }
    }
}

// MARK: - Legacy voice packet (UDPTunnel payload)

/// Mumble's legacy voice packet, as carried in UDPTunnel (type 1):
///   header byte (codec << 5 | target), [session varint — server→client only],
///   sequence varint, length varint (bit 0x2000 = terminator), Opus bytes.
enum MumbleVoicePacket {
    static let opusCodec: UInt8 = 4

    /// Client → server packet (no session field).
    static func encode(sequence: UInt64, opus: Data, terminator: Bool, target: UInt8 = 0) -> Data {
        var p = Data([opusCodec << 5 | (target & 0x1F)])
        p.append(MumbleVarint.encode(sequence))
        var len = UInt64(opus.count & 0x1FFF)
        if terminator { len |= 0x2000 }
        p.append(MumbleVarint.encode(len))
        p.append(opus)
        return p
    }

    struct Inbound: Equatable {
        let session: UInt32
        let sequence: UInt64
        let opus: Data
        let terminator: Bool
    }

    /// Server → client packet. Nil for non-Opus or malformed packets.
    /// Trailing positional audio data, if any, is ignored.
    static func decode(_ p: Data) -> Inbound? {
        guard let header = p.first, header >> 5 == opusCodec else { return nil }
        var i = p.startIndex + 1
        guard let session = MumbleVarint.decode(p, &i),
              let seq = MumbleVarint.decode(p, &i),
              let lenField = MumbleVarint.decode(p, &i) else { return nil }
        let len = Int(lenField & 0x1FFF)
        guard p.endIndex - i >= len else { return nil }
        return Inbound(session: UInt32(truncatingIfNeeded: session), sequence: seq,
                       opus: p.subdata(in: i ..< i + len), terminator: lenField & 0x2000 != 0)
    }
}
