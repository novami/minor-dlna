import Foundation

/// Packets of an MPEG transport stream: one packet per PES packet of the streams the program map lists.
nonisolated final class TSReader: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let src: ByteSource
	private let lay: MPEGTS.Layout
	private let pids: [Int: Int] // PID -> index in file.tracks

	private struct Assembly {
		var data: [UInt8] = []
		var pts: Int64?
		var dts: Int64?
		var keyHint = false
		/// Where its first TS packet starts in the file.
		var offset: Int64 = 0
	}

	private var assemblies: [Int: Assembly] = [:]
	private var lastPTS: [Int: Int64] = [:]
	private var ready: [Packet] = []
	/// File positions of the ready packets, for seeking.
	private var readyOffsets: [Int64] = []
	private var readyHead = 0
	private var pos: Int64
	private var buffer: [UInt8] = []
	private var bufferStart: Int64 = 0
	private var finished = false
	/// After a seek: nothing before this presentation time goes out.
	private var floor: Int64?

	init(path: String) throws {
		src = try ByteSource(path: path)
		file = try MPEGTS.probe(src)
		guard let l = MPEGTS.layout(try src.read(0, 4096)) else { throw ContainerError.unsupported }
		lay = l
		pos = Int64(l.origin)
		pids = Dictionary(file.tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
	}

	// MARK: Reading

	func next() throws -> Packet? {
		while true {
			if readyHead < ready.count {
				defer { readyHead += 1 }
				return ready[readyHead]
			}
			ready.removeAll(keepingCapacity: true)
			readyOffsets.removeAll(keepingCapacity: true)
			readyHead = 0
			if finished { return nil }
			try fill()
		}
	}

	/// Reads a stretch of the file and turns the finished PES packets into packets.
	private func fill() throws {
		if pos + Int64(lay.size) > src.size {
			finished = true
			for pid in assemblies.keys.sorted() { finish(pid) }
			return
		}
		let count = Int(min(Int64(1 << 20) / Int64(lay.size) * Int64(lay.size), (src.size - pos) / Int64(lay.size) * Int64(lay.size)))
		let b = try src.read(pos, count)
		let base = pos
		pos += Int64(count)
		var p = 0
		while p + lay.size <= b.count {
			defer { p += lay.size }
			let t = p + lay.header
			guard b[t] == 0x47 else { continue }
			let pid = Int(b[t + 1] & 0x1F) << 8 | Int(b[t + 2])
			guard pids[pid] != nil else { continue }
			let afc = Int(b[t + 3] >> 4) & 3
			var q = t + 4
			var random = false
			if afc & 2 != 0 {
				random = b[q] > 0 && b[q + 1] & 0x40 != 0
				q += 1 + Int(b[q])
			}
			guard afc & 1 != 0, q < t + 188 else { continue }
			if b[t + 1] & 0x40 != 0 {
				finish(pid)
				start(pid, Array(b[q..<t + 188]), random: random, offset: base + Int64(p))
			} else if assemblies[pid] != nil {
				assemblies[pid]?.data += b[q..<t + 188]
			}
		}
	}

	private func start(_ pid: Int, _ payload: [UInt8], random: Bool, offset: Int64) {
		guard payload.count >= 9, payload[0] == 0, payload[1] == 0, payload[2] == 1 else { return }
		var a = Assembly(keyHint: random, offset: offset)
		let flags = payload[7], headerLen = Int(payload[8])
		if flags & 0x80 != 0, payload.count >= 14 { a.pts = unwrap(pts(payload, 9), pid, key: 0) }
		if flags & 0x40 != 0, payload.count >= 19 { a.dts = unwrap(pts(payload, 14), pid, key: 1) }
		if 9 + headerLen <= payload.count { a.data = Array(payload[(9 + headerLen)...]) }
		assemblies[pid] = a
	}

	/// 33-bit timestamps wrap after about 26 hours.
	private var wraps: [Int: Int64] = [:]
	private func unwrap(_ t: Int64, _ pid: Int, key: Int) -> Int64 {
		let id = pid << 1 | key
		var v = t + (wraps[id] ?? 0)
		if let last = lastPTS[id], v + (1 << 32) < last {
			wraps[id, default: 0] += 1 << 33
			v += 1 << 33
		}
		lastPTS[id] = v
		return v
	}

	private func pts(_ b: [UInt8], _ i: Int) -> Int64 {
		Int64(b[i] >> 1 & 7) << 30 | Int64(b[i + 1]) << 22 | Int64(b[i + 2] >> 1) << 15 | Int64(b[i + 3]) << 7 | Int64(b[i + 4] >> 1)
	}

	private func finish(_ pid: Int) {
		guard let a = assemblies.removeValue(forKey: pid), let i = pids[pid], !a.data.isEmpty, let pts = a.pts else { return }
		let track = file.tracks[i]
		let key = track.kind != .video || a.keyHint || Self.isKeyframe(a.data, track.codec)
		if let f = floor, pts < f { return }
		ready.append(Packet(track: i, data: a.data, pts: pts, dts: a.dts ?? pts, duration: 0, keyframe: key))
		readyOffsets.append(a.offset)
	}

	/// Whether the start of an access unit holds a picture that stands alone.
	static func isKeyframe(_ b: [UInt8], _ codec: String) -> Bool {
		let head = b.count > 65_536 ? Array(b[0..<65_536]) : b
		switch codec {
		case "h264": return !ElementaryParams.nalUnits(head, hevc: false, type: 5, limit: 1).isEmpty
		case "hevc": return (16...21).contains { !ElementaryParams.nalUnits(head, hevc: true, type: $0, limit: 1).isEmpty }
		default:
			var i = 0
			while i + 5 < head.count {
				if head[i] == 0, head[i + 1] == 0, head[i + 2] == 1, head[i + 3] == 0 { return head[i + 5] >> 3 & 7 == 1 }
				i += 1
			}
			return false
		}
	}

	// MARK: Seeking

	func seek(to seconds: Double) throws -> Double {
		floor = nil
		assemblies = [:]
		ready = []
		readyOffsets = []
		readyHead = 0
		finished = false
		pos = Int64(lay.origin)
		guard seconds > 0, let video = file.firstVideo, let durationMs = file.durationMs, durationMs > 0 else { return 0 }
		let vpid = file.tracks[video].id
		guard let first = try firstVideo(from: 0, pid: vpid)?.pts else { return 0 }
		let target = Int64(seconds * 90_000) + first
		// Where the video is about 12 seconds before the time: from there the last keyframe before it is found.
		let back = Int64(12 * 90_000)
		var lo: Int64 = 0, hi = src.size
		for _ in 0..<40 where hi - lo > Int64(lay.size) * 64 {
			let mid = (lo + hi) / 2 / Int64(lay.size) * Int64(lay.size)
			if let t = try firstVideo(from: mid, pid: vpid)?.pts, t <= target - back { lo = mid } else { hi = mid }
		}
		pos = Int64(lay.origin) + lo / Int64(lay.size) * Int64(lay.size)
		var best: (offset: Int64, pts: Int64)?
		scan: while !finished {
			try fill()
			for (i, p) in ready.enumerated() where p.track == video {
				if p.pts > target { break scan }
				if p.keyframe { best = (readyOffsets[i], p.pts) }
			}
			ready.removeAll()
			readyOffsets.removeAll()
		}
		assemblies = [:]
		ready = []
		readyOffsets = []
		readyHead = 0
		finished = false
		guard let key = best else {
			pos = Int64(lay.origin)
			return 0
		}
		pos = key.offset
		floor = key.pts
		return Double(key.pts - first) / 90_000
	}

	/// The first PES packet of the PID with a presentation time at or after a position.
	private func firstVideo(from offset: Int64, pid: Int) throws -> (offset: Int64, pts: Int64)? {
		var at = Int64(lay.origin) + offset / Int64(lay.size) * Int64(lay.size)
		while at + Int64(lay.size) <= src.size {
			let b = try src.read(at, Int(min(Int64(1 << 18), (src.size - at) / Int64(lay.size) * Int64(lay.size))))
			var p = 0
			while p + lay.size <= b.count {
				let t = p + lay.header
				if b[t] == 0x47, b[t + 1] & 0x40 != 0, Int(b[t + 1] & 0x1F) << 8 | Int(b[t + 2]) == pid {
					let q = t + 4 + (b[t + 3] & 0x20 != 0 ? 1 + Int(b[t + 4]) : 0)
					if q + 14 <= t + 188, b[q] == 0, b[q + 1] == 0, b[q + 2] == 1, b[q + 7] & 0x80 != 0 { return (at + Int64(p), pts(b, q + 9)) }
				}
				p += lay.size
			}
			at += Int64(b.count)
		}
		return nil
	}
}
