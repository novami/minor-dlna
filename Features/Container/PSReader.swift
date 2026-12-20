import Foundation

/// Packets of an MPEG program stream (MPG, VOB): pictures of MPEG-1/2 video and the frames of MPEG audio, AC-3 and DTS.
nonisolated final class PSReader: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let src: ByteSource
	private let index: [Int: Int] // stream key -> index in file.tracks

	/// Elementary stream bytes of one stream not yet cut into packets.
	private struct Stream {
		var data: [UInt8] = []
		/// Presentation and decode times of PES packets still ahead, with the position in `data` where their payload starts.
		var stamps: [Stamp] = []
		/// Where every PES packet of the data starts in the file, for seeking.
		var origins: [(at: Int, offset: Int64)] = []
		var current: Stamp?
		var lastPTS: Int64?
		/// Length of the last audio frame in 90 kHz ticks, the step to the next frame without a time of its own.
		var lastStep: Int64 = 2160
	}

	private typealias Cut = (units: [(range: Range<Int>, key: Bool)], used: Int)

	private struct Stamp {
		var at: Int
		var pts: Int64
		var dts: Int64?
		var used = false
	}

	private var streams: [Int: Stream] = [:]
	private var ready: [(packet: Packet, offset: Int64)] = []
	private var readyHead = 0
	private var pos: Int64 = 0
	private var finished = false
	private var floor: Int64?

	init(path: String) throws {
		src = try ByteSource(path: path)
		file = try LegacyContainers.probePS(src)
		index = Dictionary(file.tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
	}

	// MARK: Reading

	func next() throws -> Packet? {
		while true {
			if readyHead < ready.count {
				defer { readyHead += 1 }
				return ready[readyHead].packet
			}
			ready.removeAll(keepingCapacity: true)
			readyHead = 0
			if finished { return nil }
			try fill()
		}
	}

	private func fill() throws {
		let b = try src.read(pos, 1 << 20)
		guard b.count > 16 else {
			finished = true
			for key in streams.keys.sorted() { cut(key, final: true) }
			return
		}
		var p = 0
		var consumed = 0
		while p + 9 < b.count {
			guard b[p] == 0, b[p + 1] == 0, b[p + 2] == 1 else { p += 1; continue }
			let id = Int(b[p + 3])
			if id == 0xBA {
				p += b[p + 4] >> 6 == 1 ? 14 + Int(b[p + 13] & 7) : 12
				consumed = p
				continue
			}
			guard id >= 0xBB, id != 0xFF else { p += 4; continue }
			let len = Int(b[p + 4]) << 8 | Int(b[p + 5])
			guard p + 6 + len <= b.count else { break } // the packet continues in the next read
			if id == 0xBD || (0xC0...0xEF).contains(id) { pes(b, p, p + 6 + len, id: id, offset: pos + Int64(p)) }
			p += 6 + len
			consumed = p
		}
		pos += Int64(consumed > 0 ? consumed : max(b.count - 16, 1))
	}

	private func pes(_ b: [UInt8], _ p: Int, _ end: Int, id: Int, offset: Int64) {
		var i = p + 6
		var pts: Int64?, dts: Int64?
		if b[i] >> 6 == 2 {
			guard i + 3 <= end else { return }
			let flags = b[i + 1]
			let payload = i + 3 + Int(b[i + 2])
			if flags & 0x80 != 0, i + 8 <= end { pts = stamp(b, i + 3) }
			if flags & 0x40 != 0, i + 13 <= end { dts = stamp(b, i + 8) }
			i = payload
		} else {
			while i < end, b[i] == 0xFF { i += 1 }
			if i < end, b[i] & 0xC0 == 0x40 { i += 2 }
			guard i < end else { return }
			switch b[i] >> 4 {
			case 2: pts = i + 5 <= end ? stamp(b, i) : nil; i += 5
			case 3: if i + 10 <= end { pts = stamp(b, i); dts = stamp(b, i + 5) }; i += 10
			default: i += 1
			}
		}
		guard i <= end else { return }
		var key = id
		if id == 0xBD {
			guard i < end else { return }
			key = 0x100 | Int(b[i])
			i += b[i] >= 0xA0 && b[i] <= 0xA7 ? 7 : b[i] >= 0x80 && b[i] <= 0x8F ? 4 : 1
		}
		guard index[key] != nil, i <= end else { return }
		var s = streams[key] ?? Stream()
		if let t = pts { s.stamps.append(Stamp(at: s.data.count, pts: t, dts: dts)) }
		s.origins.append((s.data.count, offset))
		s.data += b[i..<end]
		streams[key] = s
		cut(key, final: false)
	}

	private func stamp(_ b: [UInt8], _ i: Int) -> Int64 {
		Int64(b[i] >> 1 & 7) << 30 | Int64(b[i + 1]) << 22 | Int64(b[i + 2] >> 1) << 15 | Int64(b[i + 3]) << 7 | Int64(b[i + 4] >> 1)
	}

	// MARK: Cutting packets

	private func cut(_ key: Int, final: Bool) {
		guard var s = streams[key], let t = index[key] else { return }
		let track = file.tracks[t]
		let video = track.kind == .video
		let cut: Cut = video ? Self.pictures(s.data, final: final) : Self.frames(s.data, codec: track.codec, final: final)
		let (units, used) = (cut.units, cut.used)
		for u in units {
			// A picture takes the time of the PES packet its start code is in, a frame that of the packet it starts in.
			let at = video ? Self.pictureStart(s.data, u.range) : u.range.lowerBound
			while let st = s.stamps.first, st.at <= at {
				s.current = st
				s.stamps.removeFirst()
			}
			var pts: Int64, dts: Int64?
			if var cur = s.current, !cur.used {
				(pts, dts) = (cur.pts, cur.dts)
				cur.used = true
				s.current = cur
			} else if let last = s.lastPTS {
				// No time of its own: the previous one plus a picture or frame.
				pts = last + (video ? 3600 : s.lastStep)
			} else {
				continue
			}
			s.lastPTS = pts
			if !video { s.lastStep = Self.frameTicks(s.data, u.range.lowerBound, codec: track.codec, rate: track.sampleRate ?? 48_000) }
			if let f = floor, pts < f { continue }
			let offset = s.origins.last { $0.at <= u.range.lowerBound }?.offset ?? pos
			ready.append((Packet(track: t, data: Array(s.data[u.range]), pts: pts, dts: dts ?? pts, duration: 0, keyframe: u.key), offset))
		}
		if used > 0 {
			s.data.removeFirst(used)
			s.stamps = s.stamps.map { Stamp(at: $0.at - used, pts: $0.pts, dts: $0.dts) }
			let keep = s.origins.last { $0.at <= used }
			s.origins = (keep.map { [(0, $0.offset)] } ?? []) + s.origins.filter { $0.at > used }.map { ($0.at - used, $0.offset) }
		}
		streams[key] = s
	}

	private static func pictureStart(_ d: [UInt8], _ r: Range<Int>) -> Int {
		var i = r.lowerBound
		while i + 3 < r.upperBound {
			if d[i] == 0, d[i + 1] == 0, d[i + 2] == 1, d[i + 3] == 0 { return i }
			i += 1
		}
		return r.lowerBound
	}

	/// Pictures of MPEG-1/2 video: a picture with the sequence and group headers before it and its slices after.
	private static func pictures(_ d: [UInt8], final: Bool) -> (units: [(range: Range<Int>, key: Bool)], used: Int) {
		var units: [(Range<Int>, Bool)] = []
		var start: Int?
		var inPicture = false
		var key = false
		var i = 0
		while i + 5 < d.count {
			guard d[i] == 0, d[i + 1] == 0, d[i + 2] == 1 else { i += 1; continue }
			let code = d[i + 3]
			if code == 0xB3 || code == 0xB8 || code == 0 {
				if inPicture, let s = start {
					units.append((s..<i, key))
					start = nil
					inPicture = false
					key = false
				}
				if start == nil { start = i }
				if code == 0 {
					inPicture = true
					key = d[i + 5] >> 3 & 7 == 1
				}
			}
			i += 4
		}
		if final, inPicture, let s = start {
			units.append((s..<d.count, key))
			return (units, d.count)
		}
		return (units, start ?? max(d.count - 3, 0))
	}

	private static let ac3Sizes: [[Int]] = [
		[64, 64, 80, 80, 96, 96, 112, 112, 128, 128, 160, 160, 192, 192, 224, 224, 256, 256, 320, 320, 384, 384,
		 448, 448, 512, 512, 640, 640, 768, 768, 896, 896, 1024, 1024, 1152, 1152, 1280, 1280],
		[69, 70, 87, 88, 104, 105, 121, 122, 139, 140, 174, 175, 208, 209, 243, 244, 278, 279, 348, 349, 417, 418,
		 487, 488, 557, 558, 696, 697, 835, 836, 975, 976, 1114, 1115, 1253, 1254, 1393, 1394],
		[96, 96, 120, 120, 144, 144, 168, 168, 192, 192, 240, 240, 288, 288, 336, 336, 384, 384, 480, 480, 576, 576,
		 672, 672, 768, 768, 960, 960, 1152, 1152, 1344, 1344, 1536, 1536, 1728, 1728, 1920, 1920],
	]

	/// Whole frames of an audio stream; the bytes of a frame still incomplete stay for the next call.
	/// Duration of the audio frame at `i`, in 90 kHz ticks.
	private static func frameTicks(_ d: [UInt8], _ i: Int, codec: String, rate: Int) -> Int64 {
		var samples = 1152
		switch codec {
		case "ac3": samples = 1536
		case "dts": samples = ((Int(d[i + 4] & 1) << 6 | Int(d[i + 5] >> 2)) + 1) * 32
		case "mp1": samples = 384
		case "mp3": samples = d[i + 1] & 0x08 == 0 ? 576 : 1152
		default: break
		}
		return Int64(samples) * 90_000 / Int64(max(rate, 1))
	}

	private static func frames(_ d: [UInt8], codec: String, final: Bool) -> (units: [(range: Range<Int>, key: Bool)], used: Int) {
		var units: [(Range<Int>, Bool)] = []
		var i = 0
		while i + 8 < d.count {
			var length = 0
			switch codec {
			case "ac3":
				if d[i] == 0x0B, d[i + 1] == 0x77 {
					let fs = Int(d[i + 4] >> 6), code = Int(d[i + 4] & 0x3F)
					if fs < 3, code < 38 { length = ac3Sizes[fs][code] * 2 }
				}
			case "dts":
				if d[i] == 0x7F, d[i + 1] == 0xFE, d[i + 2] == 0x80, d[i + 3] == 0x01 { length = (Int(d[i + 5] & 3) << 12 | Int(d[i + 6]) << 4 | Int(d[i + 7] >> 4)) + 1 }
			default:
				if d[i] == 0xFF, d[i + 1] & 0xE0 == 0xE0, d[i + 1] & 0x06 != 0, ["", "mp1", "mp2", "mp3"][4 - Int(d[i + 1] >> 1 & 3)] == codec {
					length = ElementaryParams.mpegFrameLength(Array(d[i..<i + 4]))
				}
			}
			if length == 0 {
				i += 1
			} else if i + length <= d.count {
				units.append((i..<i + length, true))
				i += length
			} else {
				break
			}
		}
		_ = final
		return (units, i)
	}

	// MARK: Seeking

	func seek(to seconds: Double) throws -> Double {
		streams = [:]
		ready = []
		readyHead = 0
		finished = false
		floor = nil
		pos = 0
		guard seconds > 0, let video = file.firstVideo, let durationMs = file.durationMs, durationMs > 0 else { return 0 }
		// The file is read from a point about 12 seconds before the time, and the last I picture before it is kept.
		let fraction = max(seconds - 12, 0) / (Double(durationMs) / 1000)
		pos = Int64(Double(src.size) * min(fraction, 0.999))
		guard let first = try firstTime(video) else { return 0 }
		let target = Int64(seconds * 90_000) + first
		var best: (offset: Int64, pts: Int64)?
		scan: while !finished {
			try fill()
			for r in ready where r.packet.track == video {
				if r.packet.pts > target { break scan }
				if r.packet.keyframe { best = (r.offset, r.packet.pts) }
			}
			ready.removeAll()
		}
		streams = [:]
		ready = []
		readyHead = 0
		finished = false
		guard let key = best else {
			pos = 0
			return 0
		}
		pos = key.offset
		floor = key.pts
		return Double(key.pts - first) / 90_000
	}

	/// The presentation time of the first picture of the file.
	private func firstTime(_ video: Int) throws -> Int64? {
		let saved = (pos, streams, ready)
		pos = 0
		streams = [:]
		ready = []
		defer { (pos, streams, ready) = saved }
		while !ready.contains(where: { $0.packet.track == video }), !finished { try fill() }
		finished = false
		return ready.first { $0.packet.track == video }?.packet.pts
	}
}
