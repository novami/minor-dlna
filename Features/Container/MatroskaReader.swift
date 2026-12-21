import Foundation

/// Packets of a Matroska or WebM file.
nonisolated final class MatroskaReader: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let src: ByteSource
	private let layout: Matroska.Layout
	private let index: [Int: Int] // track number -> index in file.tracks

	private var pos: Int64
	private var clusterTime: Int64 = 0
	private var queue: [Packet] = []
	private var ready: [Packet] = []
	private var readyHead = 0
	private var cache: [UInt8] = []
	private var cacheStart: Int64 = 0
	/// After a seek, packets are held back until the first video keyframe shows where playback starts.
	private var waitingForKey = false
	private var held: [Packet] = []
	private var startedAt = 0.0
	private var cuePoints: [(time: Int64, cluster: Int64)]?

	init(path: String) throws {
		src = try ByteSource(path: path)
		let opened = try Matroska.open(src)
		file = opened.file
		layout = opened.layout
		index = Dictionary(opened.file.tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
		guard let first = opened.layout.firstCluster else { throw ContainerError.invalid("no clusters") }
		pos = first
	}

	// MARK: Reading

	private func bytes(_ offset: Int64, _ count: Int) throws -> [UInt8] {
		if offset >= cacheStart, offset + Int64(count) <= cacheStart + Int64(cache.count) {
			let s = Int(offset - cacheStart)
			return Array(cache[s..<s + count])
		}
		cache = try src.read(offset, max(count, 4 << 20))
		cacheStart = offset
		guard cache.count >= count else { throw ContainerError.truncated }
		return Array(cache[0..<count])
	}

	private func header(_ offset: Int64) throws -> EBML.Header? {
		let b = try bytes(offset, Int(min(12, max(layout.segmentEnd - offset, 0))))
		return EBML.header(b)
	}

	func next() throws -> Packet? {
		while true {
			if readyHead < ready.count {
				defer { readyHead += 1 }
				return ready[readyHead]
			}
			ready.removeAll(keepingCapacity: true)
			readyHead = 0
			if !queue.isEmpty {
				let batch = queue
				queue.removeAll(keepingCapacity: true)
				for p in batch { filter(p) }
				continue
			}
			guard pos + 2 < layout.segmentEnd, let h = try header(pos) else { return nil }
			let body = pos + Int64(h.length)
			switch h.id {
			case 0x1F43B675: // Cluster: its children follow
				pos = body
			case 0xE7: // Timecode
				guard let size = h.size, size <= 8 else { return nil }
				clusterTime = Int64(clamping: EBML.uint(ArraySlice(try bytes(body, Int(size)))))
				pos = body + size
			case 0xA3: // SimpleBlock
				guard let size = h.size, body + size <= layout.segmentEnd, size < Int64(ByteSource.maxRead) else { return nil }
				try simpleBlock(at: body, size: Int(size))
				pos = body + size
			case 0xA0: // BlockGroup
				guard let size = h.size, body + size <= layout.segmentEnd, size < Int64(ByteSource.maxRead) else { return nil }
				try group(try bytes(body, Int(size)))
				pos = body + size
			default:
				guard let size = h.size, body + size <= layout.segmentEnd else { return nil }
				pos = body + size
			}
		}
	}

	/// After a seek nothing goes out before the first video keyframe; audio from before it is dropped.
	private func filter(_ p: Packet) {
		guard waitingForKey else { return ready.append(p) }
		let video = file.firstVideo
		if video == nil || (p.track == video && p.keyframe) {
			waitingForKey = false
			let start = Double(p.pts) / Double(file.tracks[p.track].timescale)
			startedAt = start
			ready += held.filter { Double($0.pts) / Double(file.tracks[$0.track].timescale) >= start }
			held.removeAll()
			ready.append(p)
		} else if p.track != video {
			held.append(p)
		}
	}

	/// A SimpleBlock without lacing, the usual case, is read straight into its packet.
	private func simpleBlock(at body: Int64, size: Int) throws {
		let head = try bytes(body, min(size, 16))
		guard let first = head.first, first != 0 else { throw ContainerError.invalid("bad block") }
		let n = first.leadingZeroBitCount + 1
		guard head.count >= n + 3, size >= n + 3 else { throw ContainerError.truncated }
		guard head[n + 2] & 0x06 == 0, let ti = index[Int(try EBML.uintBytes(Array(head[0..<n])))] else {
			return try block(try bytes(body, size), keyframeFlag: true, duration: nil, reference: false)
		}
		let track = file.tracks[ti]
		let rel = Int64(Int16(bitPattern: UInt16(head[n]) << 8 | UInt16(head[n + 1])))
		let frame = try bytes(body + Int64(n + 3), size - n - 3)
		let nominal = track.defaultDuration.map { $0 * Int64(track.timescale) / 1_000_000_000 } ?? 0
		queue.append(Packet(track: ti, data: track.strippedHeader.isEmpty ? frame : track.strippedHeader + frame, pts: clusterTime + rel,
		                    duration: nominal, keyframe: head[n + 2] & 0x80 != 0))
	}

	private func group(_ b: [UInt8]) throws {
		var data: [UInt8]?
		var duration: Int64?
		var reference = false
		for c in EBML.children(b) {
			switch c.id {
			case 0xA1: data = Array(b[c.data])
			case 0x9B: duration = Int64(clamping: EBML.uint(b[c.data]))
			case 0xFB: reference = true
			default: break
			}
		}
		if let data { try block(data, keyframeFlag: false, duration: duration, reference: reference) }
	}

	/// A (Simple)Block: track number, relative time, flags, then one or several frames.
	private func block(_ b: [UInt8], keyframeFlag: Bool, duration: Int64?, reference: Bool) throws {
		guard let first = b.first, first != 0 else { throw ContainerError.invalid("bad block") }
		let n = first.leadingZeroBitCount + 1
		guard b.count >= n + 3 else { throw ContainerError.truncated }
		let number = Int(try EBML.uintBytes(Array(b[0..<n])))
		let rel = Int64(Int16(bitPattern: UInt16(b[n]) << 8 | UInt16(b[n + 1])))
		let flags = b[n + 2]
		guard let ti = index[number] else { return }
		let track = file.tracks[ti]
		let key = keyframeFlag ? flags & 0x80 != 0 : !reference
		let nominal = track.defaultDuration.map { $0 * Int64(track.timescale) / 1_000_000_000 } ?? 0
		let frames = try laced(b, from: n + 3, lacing: Int(flags >> 1) & 3)
		let time = clusterTime + rel
		for (i, f) in frames.enumerated() {
			let each = duration.map { $0 / Int64(frames.count) } ?? nominal
			queue.append(Packet(track: ti, data: track.strippedHeader.isEmpty ? f : track.strippedHeader + f, pts: time + Int64(i) * each, duration: each, keyframe: key))
		}
	}

	private func laced(_ b: [UInt8], from start: Int, lacing: Int) throws -> [[UInt8]] {
		if lacing == 0 { return [Array(b[start...])] }
		var c = Cursor(b, from: start)
		let count = try c.u8() + 1
		var sizes: [Int] = []
		switch lacing {
		case 1: // Xiph
			for _ in 0..<count - 1 {
				var s = 0
				while true {
					let x = try c.u8()
					s += x
					if x != 255 { break }
				}
				sizes.append(s)
			}
		case 3: // EBML
			var first = true
			var last = 0
			for _ in 0..<count - 1 {
				let len = b[c.pos].leadingZeroBitCount + 1
				let raw = try c.take(len)
				let v = Int(try EBML.uintBytes(raw))
				if first {
					last = v
					first = false
				} else {
					last += v - ((1 << (7 * len - 1)) - 1)
				}
				guard last >= 0 else { throw ContainerError.invalid("bad lacing") }
				sizes.append(last)
			}
		default: // fixed
			let each = (b.count - c.pos) / count
			sizes = Array(repeating: each, count: count - 1)
		}
		var out: [[UInt8]] = []
		for s in sizes { out.append(try c.take(s)) }
		out.append(try c.take(c.remaining))
		return out
	}

	// MARK: Seeking

	private func loadCues() throws -> [(time: Int64, cluster: Int64)] {
		if let cuePoints { return cuePoints }
		var points: [(Int64, Int64)] = []
		if let at = layout.cues, let h = try EBML.header(src, at: at), h.id == 0x1C53BB6B, let size = h.size, size < 64 << 20 {
			let b = try src.readExactly(at + Int64(h.length), Int(size))
			let videoNumber = file.firstVideo.map { file.tracks[$0].id }
			for point in EBML.children(b) where point.id == 0xBB {
				let body = Array(b[point.data])
				var time: Int64 = 0
				var cluster: Int64?
				var wanted = videoNumber == nil
				for c in EBML.children(body) {
					if c.id == 0xB3 { time = Int64(clamping: EBML.uint(body[c.data])) }
					if c.id == 0xB7 {
						let tp = Array(body[c.data])
						for x in EBML.children(tp) {
							if x.id == 0xF7, Int(EBML.uint(tp[x.data])) == videoNumber { wanted = true }
							if x.id == 0xF1, cluster == nil { cluster = Int64(clamping: EBML.uint(tp[x.data])) }
						}
					}
				}
				if wanted, let cluster { points.append((time, layout.segmentStart + cluster)) }
			}
		}
		cuePoints = points.sorted { $0.0 < $1.0 }
		return cuePoints ?? []
	}

	func seek(to seconds: Double) throws -> Double {
		guard seconds > 0 else {
			pos = layout.firstCluster ?? pos
			reset()
			return 0
		}
		let video = file.firstVideo
		let scale = Double(file.tracks[video ?? 0].timescale)
		let target = Int64(seconds * scale)
		let cues = try loadCues()
		var from = layout.firstCluster ?? pos
		if let c = cues.last(where: { $0.time <= target }) {
			from = c.cluster
		} else if cues.isEmpty {
			from = try clusterBefore(target) ?? from
		}
		pos = from
		reset()
		waitingForKey = true
		// Read ahead to the keyframe: its time is where the stream starts.
		guard let p = try next() else { return seconds }
		ready.insert(p, at: readyHead)
		return startedAt
	}

	private func reset() {
		queue.removeAll()
		ready.removeAll()
		readyHead = 0
		held.removeAll()
		waitingForKey = false
		clusterTime = 0
	}

	/// Without cues: walks the cluster headers and takes the last cluster starting at or before the time.
	private func clusterBefore(_ target: Int64) throws -> Int64? {
		var p = layout.firstCluster ?? layout.segmentStart
		var best: Int64?
		var steps = 0
		while p + 12 < layout.segmentEnd, steps < 5_000_000 {
			steps += 1
			guard let h = try header(p), let size = h.size else { break }
			if h.id == 0x1F43B675 {
				let t = try bytes(p + Int64(h.length), 12)
				if let e = EBML.header(t), e.id == 0xE7, let s = e.size, s <= 8 {
					let time = Int64(clamping: EBML.uint(ArraySlice(t[e.length..<e.length + Int(s)])))
					if time > target { break }
					best = p
				}
			}
			p += Int64(h.length) + size
		}
		return best
	}
}
