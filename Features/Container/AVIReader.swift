import Foundation

/// Packets of an AVI file, from its index or, without one, from a walk over the chunks.
nonisolated enum AVIReader {
	static func open(path: String) throws -> SampleReader {
		let src = try ByteSource(path: path)
		let file = try LegacyContainers.probeAVI(src)
		let byNumber = Dictionary(file.tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })

		// Chunks of the movie list in file order: stream, flags, position of the data, size.
		var chunks: [(stream: Int, key: Bool?, offset: Int64, size: Int)] = []
		var moviStart: Int64 = 0
		var index: [(stream: Int, key: Bool, offset: Int64, size: Int)] = []
		var p: Int64 = 12
		var steps = 0
		while p + 12 <= src.size, steps < 1_000_000 {
			steps += 1
			let h = try src.read(p, 12)
			guard h.count == 12 else { break }
			let id = String(decoding: h[0..<4], as: UTF8.self)
			let size = Int64(Array(h[4..<8].reversed()).bigEndian)
			if id == "LIST", String(decoding: h[8..<12], as: UTF8.self) == "movi" {
				moviStart = p + 8
				try walk(src, from: p + 12, to: min(p + 8 + size, src.size), &chunks)
			} else if id == "idx1", size < 256 << 20 {
				let b = try src.readExactly(p + 8, Int(size))
				for i in stride(from: 0, to: b.count - 15, by: 16) {
					guard let n = stream(of: Array(b[i..<i + 4])) else { continue }
					let flags = Int(Array(b[i + 4..<i + 8].reversed()).bigEndian)
					index.append((n, flags & 0x10 != 0, Int64(Array(b[i + 8..<i + 12].reversed()).bigEndian), Int(Array(b[i + 12..<i + 16].reversed()).bigEndian)))
				}
			}
			p += 8 + size + (size & 1)
		}
		guard !chunks.isEmpty else { throw ContainerError.invalid("no chunks") }
		var samples = Array(repeating: Samples(), count: file.tracks.count)
		var blocks = Array(repeating: Int64(0), count: file.tracks.count)
		var slots = Array(repeating: Int64(0), count: file.tracks.count)
		var sync = Array(repeating: [Int](), count: file.tracks.count)
		var allSync = Array(repeating: true, count: file.tracks.count)
		let keyAt = keyFlags(index, chunks: chunks, moviStart: moviStart)
		for c in chunks {
			guard let t = byNumber[c.stream] else { continue }
			let track = file.tracks[t]
			let scale = track.defaultDuration.map { max($0 * Int64(track.timescale) / 1_000_000_000, 1) } ?? 1
			var s = samples[t]
			let dts = track.kind == .audio && track.sampleSize > 0 ? blocks[t] * scale : slots[t] * scale
			blocks[t] += Int64(c.size / max(track.sampleSize, 1))
			slots[t] += 1
			// An empty chunk is a dropped frame: it takes its time but gives no packet.
			if c.size == 0 { continue }
			if track.kind == .video {
				let key = keyAt[c.offset] ?? isKeyframe(src, track.codec, c)
				if !key { allSync[t] = false } else { sync[t].append(s.count) }
			}
			s.offset.append(c.offset)
			s.size.append(Int32(truncatingIfNeeded: c.size))
			s.dts.append(dts)
			s.cto.append(0)
			samples[t] = s
		}
		for t in samples.indices where file.tracks[t].kind == .video && !allSync[t] { samples[t].sync = sync[t] }
		return try SampleReader(src: src, file: file, samples: samples)
	}

	/// Stream number of a chunk id such as "00dc" or "01wb".
	private static func stream(of id: [UInt8]) -> Int? {
		guard id.count == 4, let n = Int(String(decoding: id[0..<2], as: UTF8.self), radix: 16) else { return nil }
		let kind = String(decoding: id[2..<4], as: UTF8.self)
		return ["dc", "db", "wb", "tx", "pc"].contains(kind) ? n : nil
	}

	private static func walk(_ src: ByteSource, from: Int64, to: Int64, _ out: inout [(stream: Int, key: Bool?, offset: Int64, size: Int)]) throws {
		var p = from
		var steps = 0
		while p + 8 <= to, steps < 20_000_000 {
			steps += 1
			let h = try src.read(p, 12)
			guard h.count >= 8 else { return }
			let size = Int64(Array(h[4..<8].reversed()).bigEndian)
			if String(decoding: h[0..<4], as: UTF8.self) == "LIST", h.count == 12 {
				// "rec " lists group chunks; their content is part of the movie.
				try walk(src, from: p + 12, to: min(p + 8 + size, to), &out)
			} else if let n = stream(of: Array(h[0..<4])), p + 8 + size <= src.size {
				out.append((n, nil, p + 8, Int(size)))
			}
			p += 8 + size + (size & 1)
		}
	}

	/// Key frame flags of the index, by position of the chunk data.
	private static func keyFlags(_ index: [(stream: Int, key: Bool, offset: Int64, size: Int)], chunks: [(stream: Int, key: Bool?, offset: Int64, size: Int)],
	                             moviStart: Int64) -> [Int64: Bool] {
		guard let first = index.first, let c = chunks.first else { return [:] }
		// Offsets are relative to the 'movi' fourcc, or absolute in some files.
		let base: Int64 = first.offset + 8 == c.offset ? 0 : moviStart
		var out: [Int64: Bool] = [:]
		for e in index { out[base + e.offset + 8] = e.key } // by the position of the data
		return out
	}

	/// Key frame detection for files without an index.
	private static func isKeyframe(_ src: ByteSource, _ codec: String, _ c: (stream: Int, key: Bool?, offset: Int64, size: Int)) -> Bool {
		guard let head = try? src.read(c.offset, min(c.size, 4096)) else { return true }
		switch codec {
		case "mpeg4", "msmpeg4v3", "msmpeg4v2", "msmpeg4v1":
			var i = 0
			while i + 4 < head.count {
				if head[i] == 0, head[i + 1] == 0, head[i + 2] == 1, head[i + 3] == 0xB6 { return i + 4 < head.count && head[i + 4] >> 6 == 0 }
				i += 1
			}
			return codec != "mpeg4"
		case "h264":
			return !ElementaryParams.nalUnits(head, hevc: false, type: 5).isEmpty
		default:
			return true
		}
	}
}
