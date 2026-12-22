import Foundation

/// Matroska and WebM: streams, duration and tags from the headers.
nonisolated enum Matroska {
	private enum Element {
		static let ebml: UInt32 = 0x1A45DFA3, segment: UInt32 = 0x18538067, seekHead: UInt32 = 0x114D9B74
		static let info: UInt32 = 0x1549A966, tracks: UInt32 = 0x1654AE6B, tags: UInt32 = 0x1254C367
		static let cues: UInt32 = 0x1C53BB6B, cluster: UInt32 = 0x1F43B675
	}

	static func sniff(_ head: [UInt8]) -> Bool {
		head.count >= 4 && head[0] == 0x1A && head[1] == 0x45 && head[2] == 0xDF && head[3] == 0xA3
	}

	/// Largest header element read into memory; tags and tracks of real files are a few kilobytes.
	private static let maxElement: Int64 = 16 << 20

	/// Where the parts of a file are, for the packet reader.
	struct Layout {
		var segmentStart: Int64 = 0
		var segmentEnd: Int64 = 0
		/// Nanoseconds per timestamp unit.
		var scale: UInt64 = 1_000_000
		var cues: Int64?
		var firstCluster: Int64?
	}

	static func probe(_ src: ByteSource) throws -> MediaFile { try open(src).file }

	static func open(_ src: ByteSource) throws -> (file: MediaFile, layout: Layout) {
		guard let eh = try EBML.header(src, at: 0), eh.id == Element.ebml, let esize = eh.size, esize < 4096,
		      let seg = try EBML.header(src, at: Int64(eh.length) + esize), seg.id == Element.segment else { throw ContainerError.unsupported }
		let start = Int64(eh.length) + esize + Int64(seg.length)
		let end = seg.size.map { min(start + $0, src.size) } ?? src.size

		var file = MediaFile(container: "matroska,webm")
		var found: [UInt32: Int64] = [:]
		var scale: UInt64 = 1_000_000
		var duration: Double?
		var parsed: Set<UInt32> = []

		/// Reads one top-level element into the file; unknown elements are skipped by the caller.
		func load(_ id: UInt32, at p: Int64, size: Int64) throws {
			guard size <= maxElement, !parsed.contains(id) else { return }
			let body = try src.readExactly(p, Int(size))
			switch id {
			case Element.info:
				for c in EBML.children(body) {
					switch c.id {
					case 0x2AD7B1: scale = max(EBML.uint(body[c.data]), 1)
					case 0x4489: duration = EBML.float(body[c.data])
					case 0x7BA9: file.tags["title"] = EBML.string(body[c.data])
					default: break
					}
				}
			case Element.tracks:
				file.tracks = EBML.children(body).filter { $0.id == 0xAE }.map { track(Array(body[$0.data])) }
			case Element.tags:
				globalTags(body, into: &file.tags)
			default: return
			}
			parsed.insert(id)
		}

		var p = start
		var steps = 0
		while p + 2 <= end, steps < 100_000 {
			steps += 1
			guard let h = try EBML.header(src, at: p) else { break }
			let body = p + Int64(h.length)
			if h.id == Element.cluster, found[Element.cluster] == nil { found[Element.cluster] = p }
			guard let size = h.size, body + size <= end else {
				if h.id == Element.cluster { break }
				throw ContainerError.truncated
			}
			switch h.id {
			case Element.seekHead where found.isEmpty:
				found = try seekEntries(src.readExactly(body, Int(min(size, 1 << 20))), base: start)
			case Element.info, Element.tracks, Element.tags:
				try load(h.id, at: body, size: size)
			case Element.cues:
				found[Element.cues] = p
			case Element.cluster:
				break
			default: break
			}
			// Everything the probe needs sits before the first cluster, except tags that the seek head points to.
			if parsed.contains(Element.info), parsed.contains(Element.tracks), h.id == Element.cluster { break }
			p = body + size
		}
		for id in [Element.info, Element.tracks, Element.tags] where !parsed.contains(id) {
			if let at = found[id], let h = try EBML.header(src, at: at), let size = h.size, h.id == id {
				try load(id, at: at + Int64(h.length), size: size)
			}
		}
		guard !file.tracks.isEmpty else { throw ContainerError.invalid("no tracks") }
		for i in file.tracks.indices where file.tracks[i].codec == "vp9" && file.tracks[i].codecPrivate.isEmpty {
			if let at = found[Element.cluster], let frame = try firstFrame(src, cluster: at, track: file.tracks[i].id),
			   let fmt = VideoParams.vp9(frame: frame) { file.tracks[i].pixFmt = fmt }
		}

		var ms = duration.map { Int(MediaTime.ticks($0, Double(scale) / 1_000_000)) }
		if ms == nil || ms == 0 { ms = try lastCueTime(src, at: found[Element.cues], scale: scale) }
		file.durationMs = ms.flatMap { $0 > 0 ? $0 : nil }
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		let layout = Layout(segmentStart: start, segmentEnd: end, scale: scale, cues: found[Element.cues], firstCluster: found[Element.cluster])
		let ticks = Int(max(1_000_000_000 / scale, 1))
		for i in file.tracks.indices { file.tracks[i].timescale = ticks }
		return (file.validated(), layout)
	}

	private static func seekEntries(_ b: [UInt8], base: Int64) -> [UInt32: Int64] {
		var out: [UInt32: Int64] = [:]
		for e in EBML.children(b) where e.id == 0x4DBB {
			var id: UInt32?
			var pos: Int64?
			let body = Array(b[e.data])
			for c in EBML.children(body) {
				if c.id == 0x53AB { id = UInt32(truncatingIfNeeded: EBML.uint(body[c.data])) }
				if c.id == 0x53AC { pos = MediaTime.clamp(EBML.uint(body[c.data])) }
			}
			if let id, let pos, out[id] == nil { out[id] = base + pos }
		}
		return out
	}

	private static func track(_ b: [UInt8]) -> MediaTrack {
		var t = MediaTrack(isDefault: true)
		var codecID = "", bitDepth: Int?, type = 0
		for c in EBML.children(b) {
			let d = b[c.data]
			switch c.id {
			case 0xD7: t.id = Int(clamping: EBML.uint(d))
			case 0x83: type = Int(clamping: EBML.uint(d))
			case 0x88: t.isDefault = EBML.uint(d) != 0
			case 0x55AA: t.isForced = EBML.uint(d) != 0
			case 0x86: codecID = EBML.string(d)
			case 0x63A2: t.codecPrivate = Array(d)
			case 0x536E: t.title = EBML.string(d)
			case 0x22B59C: t.language = EBML.string(d)
			case 0x23E383: t.defaultDuration = Int64(clamping: EBML.uint(d))
			case 0x6D80: t.strippedHeader = headerStripping(Array(d)) ?? []
			case 0xE0:
				let v = Array(d)
				for x in EBML.children(v) {
					if x.id == 0xB0 { t.width = Int(clamping: EBML.uint(v[x.data])) }
					if x.id == 0xBA { t.height = Int(clamping: EBML.uint(v[x.data])) }
					if x.id == 0x55B0 { t.colour = colour(Array(v[x.data])) }
				}
			case 0x41E4: // BlockAdditionMapping: Dolby Vision configuration
				let m = Array(d)
				var type: UInt64 = 0, extra: [UInt8] = []
				for x in EBML.children(m) {
					if x.id == 0x41E7 { type = EBML.uint(m[x.data]) }
					if x.id == 0x41ED { extra = Array(m[x.data]) }
				}
				if type == 0x6476_4343 || type == 0x6476_7643, extra.count >= 4 { t.dolbyVisionProfile = Int(extra[2] >> 1) }
			case 0xE1:
				let a = Array(d)
				for x in EBML.children(a) {
					if x.id == 0x9F { t.channels = Int(clamping: EBML.uint(a[x.data])) }
					if x.id == 0x6264 { bitDepth = Int(clamping: EBML.uint(a[x.data])) }
					if x.id == 0xB5, t.sampleRate == nil { t.sampleRate = EBML.float(a[x.data]).map { Int(MediaTime.ticks($0, 1)) } }
				}
			default: break
			}
		}
		let named = CodecNames.matroska(codecID, private: t.codecPrivate, bitDepth: bitDepth)
		t.codec = named.name
		t.kind = type == 1 ? .video : type == 2 ? .audio : type == 17 ? .subtitle : .other
		if t.kind == .video {
			t.pixFmt = pixFmt(t)
			if (t.colour?.transfer ?? 2) <= 2, let c = ElementaryParams.colour(codec: t.codec, config: t.codecPrivate), c.transfer > 2 { t.colour = c }
		}
		return t
	}

	private static func colour(_ b: [UInt8]) -> MediaTrack.Colour {
		var c = MediaTrack.Colour()
		for x in EBML.children(b) {
			let v = Int(clamping: EBML.uint(b[x.data]))
			switch x.id {
			case 0x55B1: c.matrix = v
			case 0x55BA: c.transfer = v
			case 0x55BB: c.primaries = v
			case 0x55B9: c.fullRange = v == 2
			default: break
			}
		}
		return c
	}

	/// The bytes of a "header stripping" content compression (algorithm 3), the only one in use.
	private static func headerStripping(_ b: [UInt8]) -> [UInt8]? {
		for enc in EBML.children(b) where enc.id == 0x6240 {
			let e = Array(b[enc.data])
			for comp in EBML.children(e) where comp.id == 0x5034 {
				let c = Array(e[comp.data])
				var algo: UInt64 = 0, settings: [UInt8] = []
				for x in EBML.children(c) {
					if x.id == 0x4254 { algo = EBML.uint(c[x.data]) }
					if x.id == 0x4255 { settings = Array(c[x.data]) }
				}
				if algo == 3 { return settings }
			}
		}
		return nil
	}

	private static func pixFmt(_ t: MediaTrack) -> String {
		switch t.codec {
		case "h264": return VideoParams.avcC(t.codecPrivate) ?? "yuv420p"
		case "hevc": return VideoParams.hvcC(t.codecPrivate) ?? "yuv420p"
		case "av1": return VideoParams.av1C(t.codecPrivate) ?? "yuv420p"
		case "vp9": return VideoParams.vp9(t.codecPrivate) ?? "yuv420p"
		default: return "yuv420p"
		}
	}

	/// Tags that apply to the whole file, as ffprobe's format tags.
	private static func globalTags(_ b: [UInt8], into tags: inout [String: String]) {
		for tag in EBML.children(b) where tag.id == 0x7373 {
			let body = Array(b[tag.data])
			let parts = EBML.children(body)
			let targeted = parts.contains { $0.id == 0x63C0 && EBML.children(Array(body[$0.data])).contains { [0x63C5, 0x63C9, 0x63C4, 0x63C6].contains($0.id) } }
			guard !targeted else { continue }
			for s in parts where s.id == 0x67C8 {
				let sb = Array(body[s.data])
				var name = "", value = ""
				for c in EBML.children(sb) {
					if c.id == 0x45A3 { name = EBML.string(sb[c.data]) }
					if c.id == 0x4487 { value = EBML.string(sb[c.data]) }
				}
				if !name.isEmpty, !value.isEmpty { tags[name.lowercased()] = value }
			}
		}
	}

	/// The first frame of a track in the cluster at the offset, without lacing.
	private static func firstFrame(_ src: ByteSource, cluster at: Int64, track: Int) throws -> [UInt8]? {
		guard let h = try EBML.header(src, at: at), h.id == Element.cluster else { return nil }
		let b = try src.read(at + Int64(h.length), 1 << 20)
		var p = 0
		while let e = EBML.header(b, at: p) {
			let start = p + e.length
			guard start < b.count else { return nil }
			// Sizes have at most 56 bits, so the sums below cannot overflow.
			let size = e.size.map { Int($0) } ?? b.count - start
			if e.id == 0xA3 || e.id == 0xA1 || e.id == 0xA0 {
				// A block group wraps its block; descend one level.
				if e.id == 0xA0 { p = start; continue }
				let end = min(start + size, b.count)
				var c = Cursor(b, from: start, to: end)
				let len = b[start].leadingZeroBitCount + 1
				try c.skip(len)
				let number = Int(try EBML.uintBytes(Array(b[start..<start + len])))
				try c.skip(2)
				let flags = try c.u8()
				if number == track, flags & 0x06 == 0 { return try c.take(min(c.remaining, 64)) }
			}
			guard start + size <= b.count else { return nil }
			p = start + size
		}
		return nil
	}

	/// Duration of a file without one in its header: the last cue point.
	private static func lastCueTime(_ src: ByteSource, at: Int64?, scale: UInt64) throws -> Int? {
		guard let at, let h = try EBML.header(src, at: at), h.id == Element.cues, let size = h.size, size <= maxElement else { return nil }
		let b = try src.readExactly(at + Int64(h.length), Int(size))
		var last: UInt64 = 0
		for point in EBML.children(b) where point.id == 0xBB {
			let body = Array(b[point.data])
			for c in EBML.children(body) where c.id == 0xB3 { last = max(last, EBML.uint(body[c.data])) }
		}
		return last == 0 ? nil : Int(MediaTime.ticks(Double(last), Double(scale) / 1_000_000))
	}
}
