import Foundation

/// Packets of an MP4 or MOV file, from the sample tables of the movie box and from movie fragments.
nonisolated final class MP4Reader: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let src: ByteSource

	/// Everything the reader knows about the samples of one track.
	private struct Samples {
		var offset: [Int64] = []
		var size: [Int32] = []
		var dts: [Int64] = []
		var cto: [Int32] = []
		/// Indices of sync samples, nil when every sample is one.
		var sync: [Int]?
		var shift: Int64 = 0
		var isEmpty: Bool { offset.isEmpty }
		var count: Int { offset.count }

		func pts(_ i: Int) -> Int64 { dts[i] + Int64(cto[i]) - shift }
		func isSync(_ i: Int) -> Bool { sync.map { $0.binarySearchContains(i) } ?? true }
	}

	private var samples: [Samples]
	private var cursor: [Int]
	private var cache: [UInt8] = []
	private var cacheStart: Int64 = 0

	convenience init(path: String) throws {
		let src = try ByteSource(path: path)
		try self.init(src: src, file: try MP4.probe(src, scanFragments: false))
	}

	init(src: ByteSource, file: MediaFile) throws {
		self.src = src
		self.file = file
		let moov = try MP4.movie(src)
		let byID = Dictionary(file.tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
		var built = Array(repeating: Samples(), count: file.tracks.count)
		var movieScale = 1000
		var trex: [Int: (duration: Int, size: Int, flags: Int)] = [:]
		for box in MP4.children(moov, 0..<moov.count) {
			switch box.type {
			case "mvhd":
				let v = Array(moov[box.data])
				let at = v.first == 1 ? 20 : 12
				if v.count >= at + 4 { movieScale = max(Int(Array(v[at..<at + 4]).bigEndian), 1) }
			case "trak":
				if let (id, table) = Self.table(moov, box.data, movieScale: movieScale), let i = byID[id] { built[i] = table }
			case "mvex":
				for c in MP4.children(moov, box.data) where c.type == "trex" {
					let v = Array(moov[c.data])
					if v.count >= 24 {
						trex[Int(Array(v[4..<8]).bigEndian)] = (Int(Array(v[12..<16]).bigEndian), Int(Array(v[16..<20]).bigEndian), Int(Array(v[20..<24]).bigEndian))
					}
				}
			default: break
			}
		}
		if !trex.isEmpty { try Self.fragments(src, byID, trex, &built) }
		samples = built
		cursor = Array(repeating: 0, count: built.count)
		guard samples.contains(where: { $0.isEmpty == false }) else { throw ContainerError.invalid("no samples") }
	}

	/// End of the last sample of any track, in milliseconds.
	var durationMs: Int? {
		let ends = samples.enumerated().compactMap { t, s -> Double? in
			guard let last = s.dts.last, !file.tracks[t].attachedPicture else { return nil }
			let step = s.dts.count > 1 ? last - s.dts[s.dts.count - 2] : 0
			return Double(last + step - s.shift) / Double(file.tracks[t].timescale)
		}
		return ends.max().map { Int($0 * 1000) }
	}

	// MARK: Sample tables

	private static func table(_ b: [UInt8], _ range: Range<Int>, movieScale: Int) -> (id: Int, table: Samples)? {
		var id = 0
		var s = Samples()
		var stts: [(Int, Int)] = [], ctts: [(Int, Int)] = [], stsc: [(first: Int, per: Int)] = []
		var sizes: [Int32] = [], chunks: [Int64] = [], sync: [Int]?
		var timescale = 1
		var edit: (empty: Int, mediaTime: Int)?
		for box in MP4.children(b, range) {
			if box.type == "tkhd" {
				let v = Array(b[box.data])
				let at = v.first == 1 ? 20 : 12
				if v.count >= at + 4 { id = Int(Array(v[at..<at + 4]).bigEndian) }
			} else if box.type == "edts" {
				for e in MP4.children(b, box.data) where e.type == "elst" { edit = firstEdit(Array(b[e.data]), movieScale) }
			} else if box.type == "mdia" {
				for m in MP4.children(b, box.data) {
					if m.type == "mdhd" {
						let v = Array(b[m.data])
						let at = v.first == 1 ? 20 : 12
						if v.count >= at + 4 { timescale = max(Int(Array(v[at..<at + 4]).bigEndian), 1) }
					}
					guard m.type == "minf" else { continue }
					for st in MP4.children(b, m.data) where st.type == "stbl" {
						for t in MP4.children(b, st.data) {
							let d = Array(b[t.data])
							switch t.type {
							case "stts": stts = pairs(d, 8)
							case "ctts": ctts = pairs(d, 8, signed: d.first == 1)
							case "stsz": sizes = sampleSizes(d)
							case "stsc": stsc = triples(d)
							case "stco": chunks = offsets(d, wide: false)
							case "co64": chunks = offsets(d, wide: true)
							case "stss": sync = numbers(d)
							default: break
							}
						}
					}
				}
			}
		}
		guard !sizes.isEmpty, !chunks.isEmpty, !stsc.isEmpty else { return nil }
		// Positions: samples of a chunk follow each other.
		s.size = sizes
		s.offset.reserveCapacity(sizes.count)
		var sample = 0
		for (c, base) in chunks.enumerated() {
			let per = stsc.last { $0.first <= c + 1 }?.per ?? 0
			var at = base
			for _ in 0..<per where sample < sizes.count {
				s.offset.append(at)
				at += Int64(sizes[sample])
				sample += 1
			}
		}
		guard sample == sizes.count else { return nil }
		s.dts.reserveCapacity(sizes.count)
		var t: Int64 = 0
		for (count, delta) in stts {
			for _ in 0..<count where s.dts.count < sizes.count {
				s.dts.append(t)
				t += Int64(delta)
			}
		}
		while s.dts.count < sizes.count { s.dts.append(t) }
		s.cto = Array(repeating: 0, count: sizes.count)
		var k = 0
		for (count, off) in ctts {
			for _ in 0..<count where k < sizes.count {
				s.cto[k] = Int32(truncatingIfNeeded: off)
				k += 1
			}
		}
		s.sync = sync.map { $0.map { $0 - 1 }.sorted() }
		if let e = edit { s.shift = Int64(e.mediaTime) - Int64(e.empty) * Int64(timescale) / Int64(movieScale) }
		_ = timescale
		return (id, s)
	}

	/// First non-empty edit: where in the media the presentation starts, and the empty time before it.
	private static func firstEdit(_ d: [UInt8], _ movieScale: Int) -> (empty: Int, mediaTime: Int)? {
		guard d.count >= 8 else { return nil }
		let wide = d[0] == 1
		let n = Int(Array(d[4..<8]).bigEndian), step = wide ? 20 : 12
		var empty = 0
		for i in 0..<min(n, 8) {
			let at = 8 + i * step
			guard at + step <= d.count else { break }
			let dur = wide ? Int(clamping: Array(d[at..<at + 8]).bigEndian) : Int(Array(d[at..<at + 4]).bigEndian)
			let mt = wide ? Int(Int64(bitPattern: Array(d[at + 8..<at + 16]).bigEndian)) : Int(Int32(truncatingIfNeeded: Array(d[at + 4..<at + 8]).bigEndian))
			if mt == -1 { empty += dur } else { return (empty, mt) }
		}
		return nil
	}

	private static func pairs(_ d: [UInt8], _ at: Int, signed: Bool = false) -> [(Int, Int)] {
		guard d.count >= 8 else { return [] }
		let n = min(Int(Array(d[4..<8]).bigEndian), (d.count - 8) / 8)
		return (0..<n).map { i in
			let o = 8 + i * 8
			let a = Int(Array(d[o..<o + 4]).bigEndian), v = Array(d[o + 4..<o + 8]).bigEndian
			return (a, signed ? Int(Int32(truncatingIfNeeded: v)) : Int(v))
		}
	}

	private static func sampleSizes(_ d: [UInt8]) -> [Int32] {
		guard d.count >= 12 else { return [] }
		let fixed = Int(Array(d[4..<8]).bigEndian), n = Int(Array(d[8..<12]).bigEndian)
		if fixed != 0 { return n < 50_000_000 ? Array(repeating: Int32(truncatingIfNeeded: fixed), count: n) : [] }
		let count = min(n, (d.count - 12) / 4)
		return (0..<count).map { Int32(truncatingIfNeeded: Array(d[12 + $0 * 4..<16 + $0 * 4]).bigEndian) }
	}

	private static func triples(_ d: [UInt8]) -> [(first: Int, per: Int)] {
		guard d.count >= 8 else { return [] }
		let n = min(Int(Array(d[4..<8]).bigEndian), (d.count - 8) / 12)
		return (0..<n).map { i in
			let o = 8 + i * 12
			return (Int(Array(d[o..<o + 4]).bigEndian), Int(Array(d[o + 4..<o + 8]).bigEndian))
		}
	}

	private static func offsets(_ d: [UInt8], wide: Bool) -> [Int64] {
		guard d.count >= 8 else { return [] }
		let w = wide ? 8 : 4
		let n = min(Int(Array(d[4..<8]).bigEndian), (d.count - 8) / w)
		return (0..<n).map { Int64(clamping: Array(d[8 + $0 * w..<8 + ($0 + 1) * w]).bigEndian) }
	}

	private static func numbers(_ d: [UInt8]) -> [Int] {
		guard d.count >= 8 else { return [] }
		let n = min(Int(Array(d[4..<8]).bigEndian), (d.count - 8) / 4)
		return (0..<n).map { Int(Array(d[8 + $0 * 4..<12 + $0 * 4]).bigEndian) }
	}

	// MARK: Fragments

	private static func fragments(_ src: ByteSource, _ byID: [Int: Int], _ trex: [Int: (duration: Int, size: Int, flags: Int)], _ out: inout [Samples]) throws {
		var p: Int64 = 0
		var decodeTime: [Int: Int64] = [:]
		while p + 8 <= src.size {
			let h = try src.read(p, 16)
			guard h.count >= 8 else { break }
			var size = Int64(Array(h[0..<4]).bigEndian), head: Int64 = 8
			if size == 1, h.count == 16 { size = Int64(clamping: Array(h[8..<16]).bigEndian); head = 16 } else if size == 0 { size = src.size - p }
			guard size >= head, p + size <= src.size else { break }
			if String(decoding: h[4..<8], as: UTF8.self) == "moof", size < 64 << 20 {
				let m = try src.readExactly(p, Int(size))
				for traf in MP4.children(m, Int(head)..<m.count) where traf.type == "traf" {
					parseTraf(m, traf.data, moofStart: p, byID, trex, &decodeTime, &out)
				}
			}
			p += size
		}
	}

	private static func parseTraf(_ m: [UInt8], _ r: Range<Int>, moofStart: Int64, _ byID: [Int: Int],
	                              _ trex: [Int: (duration: Int, size: Int, flags: Int)], _ decodeTime: inout [Int: Int64], _ out: inout [Samples]) {
		var id = 0, flags = 0
		var base = moofStart
		var defDur = 0, defSize = 0, defFlags = 0
		for box in MP4.children(m, r) {
			let d = Array(m[box.data])
			switch box.type {
			case "tfhd":
				guard d.count >= 8 else { return }
				flags = Int(Array(d[0..<4]).bigEndian) & 0xFFFFFF
				id = Int(Array(d[4..<8]).bigEndian)
				var c = Cursor(d, from: 8)
				let t = trex[id] ?? (0, 0, 0)
				(defDur, defSize, defFlags) = t
				if flags & 1 != 0, let v = try? c.be(8) { base = Int64(clamping: v) }
				if flags & 2 != 0 { _ = try? c.skip(4) }
				if flags & 8 != 0, let v = try? c.u32() { defDur = v }
				if flags & 0x10 != 0, let v = try? c.u32() { defSize = v }
				if flags & 0x20 != 0, let v = try? c.u32() { defFlags = v }
			case "tfdt":
				guard d.count >= 8 else { return }
				decodeTime[id] = d[0] == 1 && d.count >= 12 ? Int64(clamping: Array(d[4..<12]).bigEndian) : Int64(Array(d[4..<8]).bigEndian)
			case "trun":
				guard let ti = byID[id], d.count >= 8 else { return }
				let tf = Int(Array(d[0..<4]).bigEndian) & 0xFFFFFF
				let n = Int(Array(d[4..<8]).bigEndian)
				var c = Cursor(d, from: 8)
				var at = base
				if tf & 1 != 0, let off = try? c.u32() { at = base + Int64(Int32(truncatingIfNeeded: off)) }
				var first = defFlags
				if tf & 4 != 0, let f = try? c.u32() { first = f }
				var t = decodeTime[id] ?? out[ti].dts.last.map { $0 + Int64(defDur) } ?? 0
				for i in 0..<min(n, 1 << 22) {
					var dur = defDur, size = defSize, f = i == 0 ? first : defFlags, cto = 0
					if tf & 0x100 != 0 { guard let v = try? c.u32() else { return }; dur = v }
					if tf & 0x200 != 0 { guard let v = try? c.u32() else { return }; size = v }
					if tf & 0x400 != 0 { guard let v = try? c.u32() else { return }; f = v }
					if tf & 0x800 != 0 { guard let v = try? c.u32() else { return }; cto = Int(Int32(truncatingIfNeeded: v)) }
					out[ti].offset.append(at)
					out[ti].size.append(Int32(truncatingIfNeeded: size))
					out[ti].dts.append(t)
					out[ti].cto.append(Int32(truncatingIfNeeded: cto))
					if f & 0x10000 == 0 { out[ti].sync = (out[ti].sync ?? []) + [out[ti].offset.count - 1] }
					at += Int64(size)
					t += Int64(dur)
				}
				decodeTime[id] = t
				base = at
			default: break
			}
		}
	}

	// MARK: Reading

	private func bytes(_ offset: Int64, _ count: Int) throws -> [UInt8] {
		guard count >= 0, count <= ByteSource.maxRead else { throw ContainerError.invalid("sample too large") }
		if offset >= cacheStart, offset + Int64(count) <= cacheStart + Int64(cache.count) {
			let s = Int(offset - cacheStart)
			return Array(cache[s..<s + count])
		}
		cache = try src.read(offset, max(count, 1 << 20))
		cacheStart = offset
		guard cache.count >= count else { throw ContainerError.truncated }
		return Array(cache[0..<count])
	}

	func next() throws -> Packet? {
		// The track whose next sample is due first.
		var best: (track: Int, time: Double)?
		for (t, s) in samples.enumerated() where cursor[t] < s.count && !file.tracks[t].attachedPicture {
			let time = Double(s.dts[cursor[t]] - s.shift) / Double(file.tracks[t].timescale)
			if best == nil || time < best?.time ?? 0 { best = (t, time) }
		}
		guard let (t, _) = best else { return nil }
		let s = samples[t], i = cursor[t]
		cursor[t] += 1
		let next = i + 1 < s.count ? s.dts[i + 1] - s.dts[i] : (i > 0 ? s.dts[i] - s.dts[i - 1] : 0)
		return Packet(track: t, data: try bytes(s.offset[i], Int(s.size[i])), pts: s.pts(i), dts: s.dts[i] - s.shift, duration: next, keyframe: s.isSync(i))
	}

	func seek(to seconds: Double) throws -> Double {
		let video = file.firstVideo
		var start = seconds
		if seconds <= 0 {
			cursor = Array(repeating: 0, count: samples.count)
			return 0
		}
		if let v = video, !samples[v].isEmpty {
			let s = samples[v]
			let target = Int64(seconds * Double(file.tracks[v].timescale))
			// Last sync sample presented at or before the time.
			var key = 0
			if let sync = s.sync {
				key = sync.last { s.pts($0) <= target } ?? sync.first ?? 0
			} else {
				key = (0..<s.count).last { s.pts($0) <= target } ?? 0
			}
			start = Double(s.pts(key)) / Double(file.tracks[v].timescale)
			cursor[v] = key
		}
		for (t, s) in samples.enumerated() where t != video {
			let ticks = Int64(start * Double(file.tracks[t].timescale))
			cursor[t] = s.dts.indices.first { s.pts($0) >= ticks } ?? s.count
		}
		return start
	}
}

nonisolated private extension Array where Element == Int {
	func binarySearchContains(_ x: Int) -> Bool {
		var lo = 0, hi = count
		while lo < hi {
			let mid = (lo + hi) / 2
			if self[mid] < x { lo = mid + 1 } else { hi = mid }
		}
		return lo < count && self[lo] == x
	}
}
