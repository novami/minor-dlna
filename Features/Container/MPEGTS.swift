import Foundation

/// MPEG transport streams and their Blu-ray flavour (M2TS, 192-byte packets).
nonisolated enum MPEGTS {
	struct Layout {
		/// Bytes per packet: 188, or 192 with the 4-byte timestamp of M2TS in front.
		let size: Int
		/// Offset of the first packet in the file.
		let origin: Int
		var header: Int { size - 188 }
	}

	private struct Elementary {
		var pid: Int
		var type: Int
		var descriptors: [(tag: Int, data: [UInt8])]
		var payload: [UInt8] = []
		var firstPTS: Int?
	}

	private static let window = 12 << 20
	private static let payloadLimit = 1 << 20

	static func sniff(_ head: [UInt8]) -> Bool { layout(head) != nil }

	static func layout(_ b: [UInt8]) -> Layout? {
		for size in [188, 192] {
			let header = size - 188
			for o in 0..<size where b.count > o + header + 5 * size {
				if (0..<6).allSatisfy({ b[o + header + $0 * size] == 0x47 }) { return Layout(size: size, origin: o) }
			}
		}
		return nil
	}

	static func probe(_ src: ByteSource) throws -> MediaFile {
		let head = try src.read(0, 4096)
		guard let lay = layout(head) else { throw ContainerError.unsupported }
		let data = try src.read(0, min(Int(src.size), window))

		var pmtPID: Int?
		var streams: [Elementary] = []
		var section: [UInt8] = []
		var sectionPID = -1
		var p = lay.origin

		while p + lay.size <= data.count {
			defer { p += lay.size }
			let t = p + lay.header
			guard data[t] == 0x47 else { continue }
			let pusi = data[t + 1] & 0x40 != 0
			let pid = Int(data[t + 1] & 0x1F) << 8 | Int(data[t + 2])
			let afc = Int(data[t + 3] >> 4) & 3
			var q = t + 4
			if afc & 2 != 0 { q += 1 + Int(data[q]) }
			guard afc & 1 != 0, q < t + 188 else { continue }
			let payload = data[q..<t + 188]

			if pid == 0 || pid == pmtPID {
				if pusi {
					section = Array(payload.dropFirst(Int(payload.first ?? 0) + 1))
					sectionPID = pid
				} else if sectionPID == pid {
					section += payload
				}
				if section.count >= 3 {
					let len = Int(section[1] & 0x0F) << 8 | Int(section[2])
					if section.count >= len + 3 {
						if pid == 0, pmtPID == nil { pmtPID = pat(section) }
						if pid == pmtPID, streams.isEmpty { streams = pmt(section) }
						section = []
						sectionPID = -1
					}
				}
			} else if let i = streams.firstIndex(where: { $0.pid == pid }), streams[i].payload.count < payloadLimit {
				var es = Array(payload)
				if pusi, es.count >= 9, es[0] == 0, es[1] == 0, es[2] == 1 {
					if es[7] & 0x80 != 0, es.count >= 14 { streams[i].firstPTS = streams[i].firstPTS ?? pts(es, 9) }
					let headerLen = 9 + Int(es[8])
					es = headerLen <= es.count ? Array(es[headerLen...]) : []
				}
				streams[i].payload += es
			}
			// Every stream has enough data to read its parameters from.
			if !streams.isEmpty, streams.allSatisfy({ $0.payload.count >= 256 << 10 }) { break }
		}
		guard !streams.isEmpty else { throw ContainerError.invalid("no program") }

		var file = MediaFile(container: "mpegts")
		for s in streams {
			guard var t = track(s) else { continue }
			t.timescale = 90_000
			t.inTransportForm = true
			file.tracks.append(t)
		}
		guard !file.tracks.isEmpty else { throw ContainerError.invalid("no streams") }

		// As ffprobe: from the earliest first timestamp to the end of the last frame of any stream.
		if let start = streams.compactMap(\.firstPTS).min() {
			let tail = try lastTimestamps(src, lay, pids: Set(file.tracks.map(\.id)))
			var end: Int?
			for (pid, times) in tail {
				let sorted = Set(times).sorted()
				// Only video has a steady frame time to add; audio packets hold several frames.
				let isVideo = file.tracks.first { $0.id == pid }?.kind == .video
				let step = isVideo ? zip(sorted, sorted.dropFirst()).map { $1 - $0 }.filter { $0 > 0 }.min() ?? 0 : 0
				let e = (sorted.last ?? 0) + step
				end = max(end ?? e, e)
			}
			if let end {
				let d = (end - start + (1 << 33)) % (1 << 33)
				if d > 0 { file.durationMs = d * 1000 / 90_000 }
			}
		}
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		return file
	}

	private static func pts(_ b: [UInt8], _ i: Int) -> Int {
		Int(b[i] >> 1 & 7) << 30 | Int(b[i + 1]) << 22 | Int(b[i + 2] >> 1) << 15 | Int(b[i + 3]) << 7 | Int(b[i + 4] >> 1)
	}

	/// Presentation timestamps found in the last megabytes of the file, per stream.
	private static func lastTimestamps(_ src: ByteSource, _ lay: Layout, pids: Set<Int>) throws -> [Int: [Int]] {
		let tail = Int64(min(src.size, 3 << 20))
		let start = Int64(lay.origin) + max((src.size - tail - Int64(lay.origin)) / Int64(lay.size), 0) * Int64(lay.size)
		let b = try src.read(start, Int(src.size - start))
		var out: [Int: [Int]] = [:]
		var p = lay.header
		while p + 188 <= b.count {
			defer { p += lay.size }
			guard b[p] == 0x47, b[p + 1] & 0x40 != 0 else { continue }
			let pid = Int(b[p + 1] & 0x1F) << 8 | Int(b[p + 2])
			guard pids.contains(pid) else { continue }
			var q = p + 4
			if b[p + 3] & 0x20 != 0 { q += 1 + Int(b[q]) }
			if b[p + 3] & 0x10 != 0, q + 14 <= p + 188, b[q] == 0, b[q + 1] == 0, b[q + 2] == 1, b[q + 7] & 0x80 != 0 {
				out[pid, default: []].append(pts(b, q + 9))
			}
		}
		return out
	}

	private static func pat(_ s: [UInt8]) -> Int? {
		let len = Int(s[1] & 0x0F) << 8 | Int(s[2])
		var i = 8
		while i + 4 <= min(len - 1, s.count) {
			let program = Int(s[i]) << 8 | Int(s[i + 1])
			if program != 0 { return Int(s[i + 2] & 0x1F) << 8 | Int(s[i + 3]) }
			i += 4
		}
		return nil
	}

	private static func pmt(_ s: [UInt8]) -> [Elementary] {
		guard s.count >= 12 else { return [] }
		let len = Int(s[1] & 0x0F) << 8 | Int(s[2])
		let infoLen = Int(s[10] & 0x0F) << 8 | Int(s[11])
		var i = 12 + infoLen
		let end = min(len + 3 - 4, s.count)
		var out: [Elementary] = []
		while i + 5 <= end {
			let type = Int(s[i]), pid = Int(s[i + 1] & 0x1F) << 8 | Int(s[i + 2])
			let n = Int(s[i + 3] & 0x0F) << 8 | Int(s[i + 4])
			var d: [(Int, [UInt8])] = []
			var j = i + 5
			while j + 2 <= min(i + 5 + n, end) {
				let tag = Int(s[j]), l = Int(s[j + 1])
				guard j + 2 + l <= end else { break }
				d.append((tag, Array(s[j + 2..<j + 2 + l])))
				j += 2 + l
			}
			out.append(Elementary(pid: pid, type: type, descriptors: d))
			i += 5 + n
		}
		return out
	}

	private static func track(_ s: Elementary) -> MediaTrack? {
		var t = MediaTrack(id: s.pid)
		let desc = Dictionary(s.descriptors.map { ($0.tag, $0.data) }, uniquingKeysWith: { a, _ in a })
		if let l = desc[0x0A], l.count >= 3 { t.language = String(decoding: l.prefix(3), as: UTF8.self) }
		let reg = desc[0x05].map { String(decoding: $0.prefix(4), as: UTF8.self) }
		switch s.type {
		case 0x01, 0x02:
			t.kind = .video
			t.codec = s.type == 1 ? "mpeg1video" : "mpeg2video"
			if let v = ElementaryParams.mpeg2(s.payload) { (t.width, t.height, t.pixFmt) = (v.width, v.height, v.pixFmt) }
		case 0x10:
			t.kind = .video
			t.codec = "mpeg4"
			t.pixFmt = "yuv420p"
		case 0x1B:
			t.kind = .video
			t.codec = "h264"
			if let sps = ElementaryParams.nalUnits(s.payload, hevc: false, type: 7).first, let v = ElementaryParams.h264(sps: sps) {
				(t.width, t.height, t.pixFmt) = (v.width, v.height, v.pixFmt)
			}
		case 0x24:
			t.kind = .video
			t.codec = "hevc"
			if let sps = ElementaryParams.nalUnits(s.payload, hevc: true, type: 33).first, let v = ElementaryParams.hevc(sps: sps) {
				(t.width, t.height, t.pixFmt) = (v.width, v.height, v.pixFmt)
			}
		case 0xEA:
			t.kind = .video
			t.codec = "vc1"
			t.pixFmt = "yuv420p"
			if let v = VC1Decoder.sequenceHeader(in: [UInt8](s.payload)) { (t.width, t.height, t.codecPrivate) = (v.width, v.height, v.units) }
		case 0x03, 0x04:
			t.kind = .audio
			let a = ElementaryParams.mpegAudio(s.payload)
			t.codec = a?.codec ?? "mp3"
			t.channels = a?.channels
		case 0x0F:
			t.kind = .audio
			t.codec = "aac"
			t.channels = ElementaryParams.adtsChannels(s.payload)
		case 0x11:
			t.kind = .audio
			t.codec = "aac_latm"
		case 0x81, 0xA1 where s.type == 0x81:
			t.kind = .audio
			t.codec = "ac3"
			t.channels = ElementaryParams.ac3Channels(s.payload, enhanced: false)
		case 0x87, 0x84, 0xA1:
			t.kind = .audio
			t.codec = "eac3"
			t.channels = ElementaryParams.ac3Channels(s.payload, enhanced: true)
		case 0x82, 0x85, 0x86, 0xA2:
			t.kind = .audio
			t.codec = "dts"
			t.channels = ElementaryParams.dtsChannels(s.payload)
		case 0x83:
			t.kind = .audio
			t.codec = "truehd"
		case 0x90:
			t.kind = .subtitle
			t.codec = "hdmv_pgs_subtitle"
		case 0x06:
			if desc[0x6A] != nil || reg == "AC-3" {
				t.kind = .audio
				t.codec = "ac3"
				t.channels = ElementaryParams.ac3Channels(s.payload, enhanced: false)
			} else if desc[0x7A] != nil || reg == "EAC3" {
				t.kind = .audio
				t.codec = "eac3"
				t.channels = ElementaryParams.ac3Channels(s.payload, enhanced: true)
			} else if desc[0x7B] != nil || (reg?.hasPrefix("DTS") ?? false) {
				t.kind = .audio
				t.codec = "dts"
				t.channels = ElementaryParams.dtsChannels(s.payload)
			} else if desc[0x59] != nil {
				t.kind = .subtitle
				t.codec = "dvb_subtitle"
			} else if desc[0x56] != nil {
				t.kind = .subtitle
				t.codec = "dvb_teletext"
			} else if reg == "HEVC" {
				t.kind = .video
				t.codec = "hevc"
			} else {
				return nil
			}
		default:
			return nil
		}
		return t
	}
}
