import Foundation

/// ID3v2 tags (versions 2.2 to 2.4) and the fixed ID3v1 footer.
nonisolated enum ID3 {
	struct Tag {
		var tags: [String: String] = [:]
		var hasPicture = false
		/// The bytes of the first attached picture, filled when `picture` is asked for.
		var pictureData: [UInt8]?
		/// Bytes the tag occupies at the start of the file.
		var length = 0
	}

	private static let textFrames: [String: String] = [
		"TIT2": "title", "TPE1": "artist", "TPE2": "album_artist", "TALB": "album", "TCON": "genre", "TDRC": "date", "TYER": "date",
		"TRCK": "track", "TPOS": "disc", "TCOM": "composer", "TENC": "encoded_by", "TSSE": "encoder", "TCOP": "copyright",
		"TT2": "title", "TP1": "artist", "TP2": "album_artist", "TAL": "album", "TCO": "genre", "TYE": "date", "TRK": "track", "TPA": "disc",
		"TCM": "composer",
	]

	private static let genres = [
		"Blues", "Classic Rock", "Country", "Dance", "Disco", "Funk", "Grunge", "Hip-Hop",
		"Jazz", "Metal", "New Age", "Oldies", "Other", "Pop", "R&B", "Rap",
		"Reggae", "Rock", "Techno", "Industrial", "Alternative", "Ska", "Death Metal", "Pranks",
		"Soundtrack", "Euro-Techno", "Ambient", "Trip-Hop", "Vocal", "Jazz+Funk", "Fusion", "Trance",
		"Classical", "Instrumental", "Acid", "House", "Game", "Sound Clip", "Gospel", "Noise",
		"AlternRock", "Bass", "Soul", "Punk", "Space", "Meditative", "Instrumental Pop", "Instrumental Rock",
		"Ethnic", "Gothic", "Darkwave", "Techno-Industrial", "Electronic", "Pop-Folk", "Eurodance", "Dream",
		"Southern Rock", "Comedy", "Cult", "Gangsta", "Top 40", "Christian Rap", "Pop/Funk", "Jungle",
		"Native American", "Cabaret", "New Wave", "Psychedelic", "Rave", "Showtunes", "Trailer", "Lo-Fi",
		"Tribal", "Acid Punk", "Acid Jazz", "Polka", "Retro", "Musical", "Rock & Roll", "Hard Rock",
		"Folk", "Folk-Rock", "National Folk", "Swing", "Fast Fusion", "Bebop", "Latin", "Revival",
		"Celtic", "Bluegrass", "Avantgarde", "Gothic Rock", "Progressive Rock", "Psychedelic Rock", "Symphonic Rock", "Slow Rock",
		"Big Band", "Chorus", "Easy Listening", "Acoustic", "Humour", "Speech", "Chanson", "Opera",
		"Chamber Music", "Sonata", "Symphony", "Booty Bass", "Primus", "Porn Groove", "Satire", "Slow Jam",
		"Club", "Tango", "Samba", "Folklore", "Ballad", "Power Ballad", "Rhythmic Soul", "Freestyle",
		"Duet", "Punk Rock", "Drum Solo", "A capella", "Euro-House", "Dance Hall", "Goa", "Drum & Bass",
		"Club-House", "Hardcore", "Terror", "Indie", "BritPop", "Negerpunk", "Polsk Punk", "Beat",
		"Christian Gangsta Rap", "Heavy Metal", "Black Metal", "Crossover", "Contemporary Christian", "Christian Rock", "Merengue", "Salsa",
		"Thrash Metal", "Anime", "JPop", "Synthpop",
	]

	/// "(8)", "(8)Jazz" and "8" name a genre of the ID3v1 list; any other text is the genre itself.
	static func genre(_ text: String) -> String {
		var s = Substring(text)
		if s.hasPrefix("("), let close = s.firstIndex(of: ")") {
			let number = s[s.index(after: s.startIndex)..<close]
			let rest = s[s.index(after: close)...]
			if !rest.isEmpty { return String(rest) }
			s = number
		}
		if let n = Int(s), n >= 0, n < genres.count { return genres[n] }
		return text
	}

	/// The tag at the start of the bytes, if there is one.
	static func read(_ src: ByteSource, picture: Bool = false) throws -> Tag? {
		let h = try src.read(0, 10)
		guard h.count == 10, h[0] == 0x49, h[1] == 0x44, h[2] == 0x33, h[3] >= 2, h[3] <= 4, h[5] & 0x0F == 0 else { return nil }
		let size = syncsafe(h[6...9])
		guard size > 0, size <= 16 << 20, Int64(size + 10) <= src.size else { return nil }
		var body = try src.readExactly(10, size)
		let version = Int(h[3])
		let footer = version == 4 && h[5] & 0x10 != 0
		if h[5] & 0x80 != 0, version < 4 { body = unsynchronise(body) }
		var tag = Tag(length: size + 10 + (footer ? 10 : 0))
		var p = 0
		// Extended header.
		if h[5] & 0x40 != 0, body.count > 4 {
			let n = version == 4 ? syncsafe(body[0...3]) : Int(Array(body[0..<4]).bigEndian) + 4
			p = min(max(n, 0), body.count)
		}
		let idLen = version == 2 ? 3 : 4, headLen = version == 2 ? 6 : 10
		while p + headLen <= body.count, body[p] != 0 {
			let id = String(decoding: body[p..<p + idLen], as: UTF8.self)
			let n = version == 2 ? Int(Array(body[p + 3..<p + 6]).bigEndian) : version == 4 ? syncsafe(body[p + 4..<p + 8]) : Int(Array(body[p + 4..<p + 8]).bigEndian)
			let start = p + headLen
			guard n >= 0, start + n <= body.count else { break }
			var data = Array(body[start..<start + n])
			if version == 4, body[p + 9] & 0x02 != 0 { data = unsynchronise(data) }
			if id == "APIC" || id == "PIC" {
				tag.hasPicture = true
				if picture, tag.pictureData == nil { tag.pictureData = pictureBytes(data, old: id == "PIC") }
			} else if let key = textFrames[id], let text = decode(data), !text.isEmpty {
				tag.tags[key] = key == "genre" ? genre(text) : text
			}
			p = start + n
		}
		return tag
	}

	/// The image of an APIC frame: encoding, MIME type, picture type, description, then the data.
	private static func pictureBytes(_ d: [UInt8], old: Bool) -> [UInt8]? {
		guard let enc = d.first else { return nil }
		var p = 1
		if old { p += 3 } else {
			while p < d.count, d[p] != 0 { p += 1 }
			p += 1
		}
		p += 1 // picture type
		// The description ends with a zero byte, or two for the wide encodings.
		if enc == 1 || enc == 2 {
			while p + 1 < d.count, !(d[p] == 0 && d[p + 1] == 0) { p += 2 }
			p += 2
		} else {
			while p < d.count, d[p] != 0 { p += 1 }
			p += 1
		}
		return p < d.count ? Array(d[p...]) : nil
	}

	/// ID3v1 at the end of the file; fills only what a v2 tag left out.
	static func readV1(_ src: ByteSource) throws -> (tags: [String: String], length: Int)? {
		guard src.size >= 128 else { return nil }
		let b = try src.readExactly(src.size - 128, 128)
		guard b[0] == 0x54, b[1] == 0x41, b[2] == 0x47 else { return nil }
		func field(_ r: Range<Int>) -> String? {
			let s = String(decoding: b[r].prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
			return s.isEmpty ? nil : s
		}
		var t: [String: String] = [:]
		t["title"] = field(3..<33)
		t["artist"] = field(33..<63)
		t["album"] = field(63..<93)
		t["date"] = field(93..<97)
		if b[125] == 0, b[126] != 0 { t["track"] = String(b[126]) }
		if Int(b[127]) < genres.count { t["genre"] = genres[Int(b[127])] }
		return (t, 128)
	}

	private static func syncsafe(_ b: ArraySlice<UInt8>) -> Int {
		b.reduce(0) { $0 << 7 | Int($1 & 0x7F) }
	}

	private static func unsynchronise(_ b: [UInt8]) -> [UInt8] {
		var out: [UInt8] = []
		out.reserveCapacity(b.count)
		var i = 0
		while i < b.count {
			out.append(b[i])
			if b[i] == 0xFF, i + 1 < b.count, b[i + 1] == 0 { i += 1 }
			i += 1
		}
		return out
	}

	/// Text of a frame: encoding byte, then the string; several values are joined with "/" as ffprobe does.
	private static func decode(_ d: [UInt8]) -> String? {
		guard let enc = d.first else { return nil }
		let body = Array(d.dropFirst())
		let strings: [String]
		switch enc {
		case 0: strings = split(body, wide: false).map(latin1)
		case 3: strings = split(body, wide: false).map { String(decoding: $0, as: UTF8.self) }
		case 1, 2: strings = split(body, wide: true).map { utf16($0, bigEndianDefault: enc == 2) }
		default: return nil
		}
		let joined = strings.filter { !$0.isEmpty }.joined(separator: "/")
		return joined.isEmpty ? nil : joined
	}

	private static func split(_ b: [UInt8], wide: Bool) -> [[UInt8]] {
		var out: [[UInt8]] = [], cur: [UInt8] = []
		var i = 0
		while i < b.count {
			if wide {
				if i + 1 < b.count, b[i] == 0, b[i + 1] == 0 {
					out.append(cur)
					cur = []
					i += 2
					continue
				}
				cur.append(b[i])
				if i + 1 < b.count { cur.append(b[i + 1]) }
				i += 2
			} else {
				if b[i] == 0 {
					out.append(cur)
					cur = []
				} else {
					cur.append(b[i])
				}
				i += 1
			}
		}
		if !cur.isEmpty { out.append(cur) }
		return out
	}

	private static func latin1(_ b: [UInt8]) -> String { String(b.map { Character(UnicodeScalar($0)) }) }

	private static func utf16(_ b: [UInt8], bigEndianDefault: Bool) -> String {
		var big = bigEndianDefault
		var bytes = b
		if bytes.count >= 2 {
			if bytes[0] == 0xFF, bytes[1] == 0xFE { big = false; bytes.removeFirst(2) } else if bytes[0] == 0xFE, bytes[1] == 0xFF { big = true; bytes.removeFirst(2) }
		}
		var units: [UInt16] = []
		var i = 0
		while i + 1 < bytes.count {
			units.append(big ? UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1]) : UInt16(bytes[i + 1]) << 8 | UInt16(bytes[i]))
			i += 2
		}
		return String(decoding: units, as: UTF16.self)
	}
}
