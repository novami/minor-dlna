import Foundation

/// Writes elementary stream packets as an MPEG transport stream: PAT, PMT, PES packets and PCR on the video PID.
nonisolated final class TSMuxer {
	struct Stream {
		let track: Int
		let pid: Int
		let type: Int
		let descriptors: [UInt8]
		let streamID: UInt8
		let video: Bool
		var counter = 0
	}

	private(set) var streams: [Stream]
	private let pmtPID = 0x1000
	private let pcrPID: Int
	private var psiCounter = (pat: 0, pmt: 0)
	private var lastPSI: Int64?
	private var lastPCR: Int64?
	/// PCR and PSI spacing in 90 kHz ticks.
	private let pcrInterval: Int64 = 3600, psiInterval: Int64 = 9000

	/// The stream_type and descriptors a codec has in MPEG-TS, nil when it cannot be carried.
	static func mapping(_ codec: String) -> (type: Int, descriptors: [UInt8], id: UInt8, video: Bool)? {
		switch codec {
		case "h264": return (0x1B, [], 0xE0, true)
		case "hevc": return (0x24, [], 0xE0, true)
		case "mpeg2video": return (0x02, [], 0xE0, true)
		case "mpeg1video": return (0x01, [], 0xE0, true)
		case "aac": return (0x0F, [], 0xC0, false)
		case "ac3": return (0x81, [0x05, 0x04] + Array("AC-3".utf8), 0xBD, false)
		case "eac3": return (0x87, [0x05, 0x04] + Array("EAC3".utf8), 0xBD, false)
		case "dts": return (0x82, [], 0xBD, false)
		case "mp3", "mp2", "mp1": return (0x03, [], 0xC0, false)
		default: return nil
		}
	}

	/// tracks are the selected ones, in the order of their PIDs.
	init?(selected: [(index: Int, codec: String)]) {
		var out: [Stream] = []
		for (n, s) in selected.enumerated() {
			guard let m = Self.mapping(s.codec) else { return nil }
			out.append(Stream(track: s.index, pid: 0x100 + n, type: m.type, descriptors: m.descriptors, streamID: m.id, video: m.video))
		}
		guard let first = out.first else { return nil }
		streams = out
		pcrPID = (out.first { $0.video } ?? first).pid
	}

	// MARK: Tables

	private func section(_ id: UInt8, _ body: [UInt8]) -> [UInt8] {
		var s: [UInt8] = [id, 0xB0 | UInt8((body.count + 4) >> 8), UInt8((body.count + 4) & 0xFF)] + body
		s += Self.crc(s)
		return s
	}

	private func tables() -> [UInt8] {
		var out: [UInt8] = []
		let pat = section(0x00, [0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xE0 | UInt8(pmtPID >> 8), UInt8(pmtPID & 0xFF)])
		out += packetize(pid: 0, payload: [0] + pat, counter: &psiCounter.pat, pusi: true)
		var body: [UInt8] = [0x00, 0x01, 0xC1, 0x00, 0x00, 0xE0 | UInt8(pcrPID >> 8), UInt8(pcrPID & 0xFF), 0xF0, 0x00]
		for s in streams {
			body += [UInt8(s.type), 0xE0 | UInt8(s.pid >> 8), UInt8(s.pid & 0xFF), 0xF0 | UInt8(s.descriptors.count >> 8), UInt8(s.descriptors.count & 0xFF)] + s.descriptors
		}
		out += packetize(pid: pmtPID, payload: [0] + section(0x02, body), counter: &psiCounter.pmt, pusi: true)
		return out
	}

	/// A payload of at most one section, padded with 0xFF to full packets.
	private func packetize(pid: Int, payload: [UInt8], counter: inout Int, pusi: Bool) -> [UInt8] {
		var out: [UInt8] = []
		var p = 0
		while p < payload.count {
			let n = min(184, payload.count - p)
			out += [0x47, (p == 0 && pusi ? 0x40 : 0) | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x10 | UInt8(counter & 15)]
			out += payload[p..<p + n]
			out += [UInt8](repeating: 0xFF, count: 184 - n)
			counter += 1
			p += n
		}
		return out
	}

	private static let crcTable: [UInt32] = (0..<256).map { i in
		var c = UInt32(i) << 24
		for _ in 0..<8 { c = c & 0x8000_0000 != 0 ? c << 1 ^ 0x04C1_1DB7 : c << 1 }
		return c
	}

	private static func crc(_ b: [UInt8]) -> [UInt8] {
		var c: UInt32 = 0xFFFF_FFFF
		for x in b { c = c << 8 ^ crcTable[Int((c >> 24) ^ UInt32(x)) & 0xFF] }
		return [UInt8(c >> 24), UInt8(c >> 16 & 0xFF), UInt8(c >> 8 & 0xFF), UInt8(c & 0xFF)]
	}

	// MARK: Packets

	/// Writes one access unit or audio frame. Times are in 90 kHz ticks and not negative.
	func write(stream n: Int, payload: [UInt8], pts: Int64, dts: Int64, keyframe: Bool) -> [UInt8] {
		var out: [UInt8] = []
		out.reserveCapacity(payload.count + payload.count / 180 * 4 + 1024)
		if lastPSI == nil || dts - (lastPSI ?? 0) >= psiInterval || (keyframe && streams[n].video && dts - (lastPSI ?? 0) >= psiInterval / 2) {
			out += tables()
			lastPSI = dts
		}
		let pid = streams[n].pid
		let video = streams[n].video
		let withDTS = dts != pts
		let headerLen = withDTS ? 10 : 5
		let total = 3 + headerLen + payload.count
		var head: [UInt8] = [0, 0, 1, streams[n].streamID]
		head += video || total > 0xFFFF ? [0, 0] : [UInt8(total >> 8), UInt8(total & 0xFF)]
		head += [0x84, withDTS ? 0xC0 : 0x80, UInt8(headerLen)]
		head += Self.timestamp(pts, prefix: withDTS ? 3 : 2)
		if withDTS { head += Self.timestamp(dts, prefix: 1) }
		let size = head.count + payload.count

		var p = 0 // position in the PES packet: its header, then the payload
		var first = true
		var counter = streams[n].counter
		while p < size {
			var af: [UInt8]?
			if first, pid == pcrPID, lastPCR == nil || dts - (lastPCR ?? 0) >= pcrInterval {
				let pcr = max(dts, 0) * 300
				let base = pcr / 300, ext = pcr % 300
				af = [UInt8(keyframe && video ? 0x50 : 0x10), UInt8(base >> 25 & 0xFF), UInt8(base >> 17 & 0xFF), UInt8(base >> 9 & 0xFF),
				      UInt8(base >> 1 & 0xFF), UInt8((base & 1) << 7 | 0x7E | (ext >> 8)), UInt8(ext & 0xFF)]
				lastPCR = dts
			} else if first, keyframe, video {
				af = [0x40]
			}
			let capacity = 184 - (af.map { $0.count + 1 } ?? 0)
			let take = min(capacity, size - p)
			var field = af
			if take < capacity {
				// The last packet is padded with stuffing in the adaptation field.
				let stuffing = capacity - take
				if var a = field {
					a += [UInt8](repeating: 0xFF, count: stuffing)
					field = a
				} else {
					field = stuffing == 1 ? [] : [0x00] + [UInt8](repeating: 0xFF, count: stuffing - 2)
				}
			}
			out.append(0x47)
			out.append((first ? 0x40 : 0) | UInt8(pid >> 8))
			out.append(UInt8(pid & 0xFF))
			if let f = field {
				out.append(0x30 | UInt8(counter & 15))
				out.append(UInt8(f.count))
				out += f
			} else {
				out.append(0x10 | UInt8(counter & 15))
			}
			// The bytes come from the PES header while it lasts, then from the payload.
			if p < head.count {
				let h = min(take, head.count - p)
				out += head[p..<p + h]
				out += payload[0..<take - h]
			} else {
				out += payload[p - head.count..<p - head.count + take]
			}
			counter += 1
			p += take
			first = false
		}
		streams[n].counter = counter
		return out
	}

	private static func timestamp(_ t: Int64, prefix: UInt8) -> [UInt8] {
		let v = UInt64(bitPattern: t) & 0x1_FFFF_FFFF
		let bytes: [UInt64] = [v >> 29 & 0x0E | 1, v >> 22 & 0xFF, v >> 14 & 0xFE | 1, v >> 7 & 0xFF, v << 1 & 0xFE | 1]
		var out = bytes.map { UInt8($0) }
		out[0] |= prefix << 4
		return out
	}
}
