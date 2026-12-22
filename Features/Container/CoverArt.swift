import Foundation

/// The picture embedded in an audio file: ID3 (MP3 and others), FLAC, MP4.
nonisolated enum CoverArt {
	/// The bytes of a JPEG or PNG, nil when the file has none or is not read by the app.
	static func picture(path: String) -> [UInt8]? {
		guard let src = try? ByteSource(path: path), let head = try? src.read(0, 16) else { return nil }
		if let tag = try? ID3.read(src, picture: true), let data = tag.pictureData { return data }
		if AudioFiles.sniffFLAC(head) || (try? ID3.read(src))?.length != nil { return flac(src) }
		if MP4.sniff(head) { return mp4(src) }
		return nil
	}

	private static func flac(_ src: ByteSource) -> [UInt8]? {
		var p: Int64 = Int64((try? ID3.read(src))?.length ?? 0) + 4
		while let h = try? src.read(p, 4), h.count == 4 {
			let type = Int(h[0] & 0x7F), size = Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
			if type == 6, size < 32 << 20, let b = try? src.readExactly(p + 4, size) {
				var c = Cursor(b)
				guard (try? c.skip(4)) != nil, let mime = try? c.u32(), (try? c.skip(mime)) != nil, let desc = try? c.u32(), (try? c.skip(desc + 16)) != nil,
				      let n = try? c.u32() else { return nil }
				return try? c.take(min(n, c.remaining))
			}
			p += 4 + Int64(size)
			if h[0] & 0x80 != 0 { break }
		}
		return nil
	}

	private static func mp4(_ src: ByteSource) -> [UInt8]? {
		guard let moov = try? MP4.movie(src) else { return nil }
		func find(_ range: Range<Int>, _ path: [String]) -> Range<Int>? {
			guard let first = path.first else { return range }
			for box in MP4.children(moov, range) where box.type == first {
				// "meta" is a full box in MP4: its children follow four bytes of version and flags.
				let inner = first == "meta" ? min(box.data.lowerBound + 4, box.data.upperBound)..<box.data.upperBound : box.data
				if let found = find(inner, Array(path.dropFirst())) { return found }
			}
			return nil
		}
		guard let covr = find(0..<moov.count, ["udta", "meta", "ilst", "covr"]) ?? find(0..<moov.count, ["meta", "ilst", "covr"]),
		      let data = MP4.children(moov, covr).first(where: { $0.type == "data" }), data.data.count > 8 else { return nil }
		return Array(moov[data.data.lowerBound + 8..<data.data.upperBound])
	}
}
