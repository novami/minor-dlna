import Foundation

/// Packets of an MP4 or MOV file, from the sample tables of the movie box and from movie fragments.
nonisolated enum MP4Reader {
	static func open(path: String) throws -> SampleReader {
		let src = try ByteSource(path: path)
		return try open(src: src, file: try MP4.probe(src, scanFragments: false))
	}

	static func open(src: ByteSource, file: MediaFile) throws -> SampleReader {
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
				if let (id, table) = table(moov, box.data, movieScale: movieScale), let i = byID[id] { built[i] = table }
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
		if !trex.isEmpty { try fragments(src, byID, trex, &built) }
		return try SampleReader(src: src, file: file, samples: built)
	}

	// MARK: Sample tables

	private static func table(_ b: [UInt8], _ range: Range<Int>, movieScale: Int) -> (id: Int, table: Samples)? {
		var id = 0
		var s = Samples()
		var stts: [(Int, Int)] = [], ctts: [(Int, Int)] = [], stsc: [(first: Int, per: Int)] = []
		var sizes: [Int32] = [], chunks: [Int64] = [], sync: [Int]?
		var timescale = 1
		var edit: (empty: Int64, mediaTime: Int64)?
		for box in MP4.children(b, range) {
			if box.type == "tkhd" {
				let v = Array(b[box.data])
				let at = v.first == 1 ? 20 : 12
				if v.count >= at + 4 { id = Int(Array(v[at..<at + 4]).bigEndian) }
			} else if box.type == "edts" {
				for e in MP4.children(b, box.data) where e.type == "elst" { edit = firstEdit(Array(b[e.data])) }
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
		guard !sizes.isEmpty, let offsets = positions(sizes, chunks: chunks, stsc: stsc) else { return nil }
		s.size = sizes
		s.offset = offsets
		s.dts.reserveCapacity(sizes.count)
		var t: Int64 = 0
		for (count, delta) in stts {
			for _ in 0..<min(count, sizes.count - s.dts.count) {
				s.dts.append(t)
				t += Int64(delta)
			}
		}
		while s.dts.count < sizes.count { s.dts.append(t) }
		s.cto = Array(repeating: 0, count: sizes.count)
		var k = 0
		for (count, off) in ctts {
			for _ in 0..<min(count, sizes.count - k) {
				s.cto[k] = Int32(truncatingIfNeeded: off)
				k += 1
			}
		}
		s.sync = sync.map { $0.map { $0 - 1 }.sorted() }
		if let e = edit { s.shift = e.mediaTime - MediaTime.rescale(e.empty, from: Int64(movieScale), to: Int64(timescale)) }
		return (id, s)
	}

	/// Where every sample is in the file: those of a chunk follow each other. nil when the chunks do not hold all of them.
	private static func positions(_ sizes: [Int32], chunks: [Int64], stsc: [(first: Int, per: Int)]) -> [Int64]? {
		guard !stsc.isEmpty else { return nil }
		var out: [Int64] = []
		out.reserveCapacity(sizes.count)
		var run = 0 // the entry of stsc for the chunk, they are in the order of the chunks
		for (c, base) in chunks.enumerated() {
			while run + 1 < stsc.count, stsc[run + 1].first <= c + 1 { run += 1 }
			let per = stsc[run].first <= c + 1 ? stsc[run].per : 0
			var at = base
			for _ in 0..<min(per, sizes.count - out.count) {
				let size = sizes[out.count]
				out.append(at)
				at += Int64(size)
			}
		}
		return out.count == sizes.count ? out : nil
	}

	/// First non-empty edit: where in the media the presentation starts, and the empty time before it.
	private static func firstEdit(_ d: [UInt8]) -> (empty: Int64, mediaTime: Int64)? {
		guard d.count >= 8 else { return nil }
		let wide = d[0] == 1
		let n = Int(Array(d[4..<8]).bigEndian), step = wide ? 20 : 12
		var empty: Int64 = 0
		for i in 0..<min(n, 8) {
			let at = 8 + i * step
			guard at + step <= d.count else { break }
			let dur = MediaTime.clamp(Array(d[at..<at + (wide ? 8 : 4)]).bigEndian)
			let mt = wide ? MediaTime.clamp(Int64(bitPattern: Array(d[at + 8..<at + 16]).bigEndian)) : Int64(Int32(truncatingIfNeeded: Array(d[at + 4..<at + 8]).bigEndian))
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
		return (0..<n).map { MediaTime.clamp(Array(d[8 + $0 * w..<8 + ($0 + 1) * w]).bigEndian) }
	}

	private static func numbers(_ d: [UInt8]) -> [Int] {
		guard d.count >= 8 else { return [] }
		let n = min(Int(Array(d[4..<8]).bigEndian), (d.count - 8) / 4)
		return (0..<n).map { Int(Array(d[8 + $0 * 4..<12 + $0 * 4]).bigEndian) }
	}

	// MARK: Fragments

	/// Samples of one track in the fragments; more is a damaged file (ten hours have about two million).
	private static let maxSamples = 1 << 23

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
				if flags & 1 != 0, let v = try? c.be(8) { base = MediaTime.clamp(v) }
				if flags & 2 != 0 { _ = try? c.skip(4) }
				if flags & 8 != 0, let v = try? c.u32() { defDur = v }
				if flags & 0x10 != 0, let v = try? c.u32() { defSize = v }
				if flags & 0x20 != 0, let v = try? c.u32() { defFlags = v }
			case "tfdt":
				guard d.count >= 8 else { return }
				decodeTime[id] = MediaTime.clamp(Array(d[4..<(d[0] == 1 && d.count >= 12 ? 12 : 8)]).bigEndian)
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
				var sync = out[ti].sync ?? []
				defer { if !sync.isEmpty { out[ti].sync = sync } }
				for i in 0..<min(n, maxSamples - out[ti].count) {
					var dur = defDur, size = defSize, f = i == 0 ? first : defFlags, cto = 0
					if tf & 0x100 != 0 { guard let v = try? c.u32() else { return }; dur = v }
					if tf & 0x200 != 0 { guard let v = try? c.u32() else { return }; size = v }
					if tf & 0x400 != 0 { guard let v = try? c.u32() else { return }; f = v }
					if tf & 0x800 != 0 { guard let v = try? c.u32() else { return }; cto = Int(Int32(truncatingIfNeeded: v)) }
					out[ti].offset.append(at)
					out[ti].size.append(Int32(truncatingIfNeeded: size))
					out[ti].dts.append(t)
					out[ti].cto.append(Int32(truncatingIfNeeded: cto))
					if f & 0x10000 == 0 { sync.append(out[ti].count - 1) }
					at += Int64(size)
					t += Int64(dur)
				}
				decodeTime[id] = MediaTime.clamp(t)
				base = MediaTime.clamp(at)
			default: break
			}
		}
	}
}
