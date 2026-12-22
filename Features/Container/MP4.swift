import Foundation

/// MP4, MOV and M4A: streams, duration and tags from the movie box.
nonisolated enum MP4 {
	typealias Box = (type: String, data: Range<Int>)

	private static let maxMoov = 64 << 20

	static func sniff(_ head: [UInt8]) -> Bool {
		guard head.count >= 12 else { return false }
		let t = String(decoding: head[4..<8], as: UTF8.self)
		return ["ftyp", "moov", "mdat", "free", "wide", "skip", "pnot", "styp"].contains(t)
	}

	/// Boxes inside b[range]; stops at a damaged one.
	static func children(_ b: [UInt8], _ range: Range<Int>) -> [Box] {
		var out: [Box] = []
		var p = range.lowerBound
		while p + 8 <= range.upperBound {
			var size = Int(b[p]) << 24 | Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
			var head = 8
			if size == 1 {
				guard p + 16 <= range.upperBound else { break }
				size = Int(clamping: Array(b[p + 8..<p + 16]).bigEndian)
				head = 16
			} else if size == 0 {
				size = range.upperBound - p
			}
			guard size >= head, p + size <= range.upperBound else { break }
			out.append((String(bytes: b[p + 4..<p + 8], encoding: .isoLatin1) ?? "", p + head..<p + size))
			p += size
		}
		return out
	}

	/// The contents of the movie box.
	static func movie(_ src: ByteSource) throws -> [UInt8] {
		// Top-level boxes are walked in the file; only the movie box is read.
		var p: Int64 = 0
		var steps = 0
		while p + 8 <= src.size, steps < 100_000 {
			steps += 1
			let h = try src.read(p, 16)
			guard h.count >= 8 else { break }
			var size = Int64(h[0]) << 24 | Int64(h[1]) << 16 | Int64(h[2]) << 8 | Int64(h[3])
			var head: Int64 = 8
			if size == 1, h.count == 16 {
				size = Int64(clamping: Array(h[8..<16]).bigEndian)
				head = 16
			} else if size == 0 {
				size = src.size - p
			}
			guard size >= head, p + size <= src.size else { break }
			if String(decoding: h[4..<8], as: UTF8.self) == "moov" {
				guard size - head <= Int64(maxMoov) else { throw ContainerError.unsupported }
				return try src.readExactly(p + head, Int(size - head))
			}
			p += size
		}
		throw ContainerError.invalid("no movie box")
	}

	/// scanFragments reads the movie fragments for a duration the header does not give.
	static func probe(_ src: ByteSource, scanFragments: Bool = true) throws -> MediaFile {
		let moov = try movie(src)

		var file = MediaFile(container: "mov,mp4,m4a,3gp,3g2,mj2")
		var movieScale = 0, movieDuration = 0, fragmentDuration = 0
		for box in children(moov, 0..<moov.count) {
			switch box.type {
			case "mvhd":
				let v = Array(moov[box.data])
				let off = v.first == 1 ? 20 : 12
				if v.count >= off + 8 {
					var c = Cursor(v, from: off)
					movieScale = (try? c.u32()) ?? 0
					movieDuration = v.first == 1 ? Int(clamping: (try? c.be(8)) ?? 0) : (try? c.u32()) ?? 0
				}
			case "mvex":
				for c in children(moov, box.data) where c.type == "mehd" {
					let v = Array(moov[c.data])
					if v.count >= 8 { fragmentDuration = v.first == 1 && v.count >= 12 ? Int(clamping: Array(v[4..<12]).bigEndian) : Int(clamping: Array(v[4..<8]).bigEndian) }
				}
			case "trak":
				if let t = track(moov, box.data) { file.tracks.append(t) }
			case "udta", "meta":
				readTags(moov, box, into: &file.tags, picture: &file.tracks)
			default: break
			}
		}
		guard !file.tracks.isEmpty else { throw ContainerError.invalid("no tracks") }
		let units = movieDuration > 0 ? movieDuration : fragmentDuration
		if movieScale > 0, units > 0 { file.durationMs = Int(MediaTime.rescale(Int64(units), from: Int64(movieScale), to: 1000)) }
		file = file.validated()
		if file.durationMs == nil, scanFragments, children(moov, 0..<moov.count).contains(where: { $0.type == "mvex" }) {
			file.durationMs = (try? MP4Reader.open(src: src, file: file))?.durationMs
		}
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		return file
	}

	private static func track(_ b: [UInt8], _ range: Range<Int>) -> MediaTrack? {
		var t = MediaTrack()
		var handler = ""
		for box in children(b, range) {
			switch box.type {
			case "tkhd":
				let v = Array(b[box.data])
				let idOff = v.first == 1 ? 20 : 12
				if v.count > idOff + 4 { t.id = Int(clamping: Array(v[idOff..<idOff + 4]).bigEndian) }
				t.isDefault = v.count > 3 && v[3] & 1 != 0
			case "mdia":
				for m in children(b, box.data) {
					switch m.type {
					case "mdhd":
						let v = Array(b[m.data])
						let off = v.first == 1 ? 32 : 20
						let scaleAt = v.first == 1 ? 20 : 12
						if v.count >= scaleAt + 4 { t.timescale = max(Int(Array(v[scaleAt..<scaleAt + 4]).bigEndian), 1) }
						if v.count >= off + 2 {
							let l = Int(v[off]) << 8 | Int(v[off + 1])
							let codes: [Int] = [(l >> 10) & 31, (l >> 5) & 31, l & 31]
							let chars: [Unicode.Scalar] = codes.map { Unicode.Scalar(UInt8($0 + 0x60)) }
							t.language = chars.count == 3 && l != 0 ? String(String.UnicodeScalarView(chars)) : nil
						}
					case "hdlr":
						let v = Array(b[m.data])
						if v.count >= 12 { handler = String(decoding: v[8..<12], as: UTF8.self) }
					case "minf":
						for s in children(b, m.data) where s.type == "stbl" {
							for e in children(b, s.data) where e.type == "stsd" { sampleEntry(b, e.data, handler, &t) }
						}
					default: break
					}
				}
			default: break
			}
		}
		switch handler {
		case "vide": t.kind = .video
		case "soun": t.kind = .audio
		case "subt", "sbtl", "text", "clcp": t.kind = .subtitle
		default: return nil
		}
		return t.codec.isEmpty ? nil : t
	}

	/// First entry of the sample description.
	private static func sampleEntry(_ b: [UInt8], _ stsd: Range<Int>, _ handler: String, _ t: inout MediaTrack) {
		guard stsd.count >= 16 else { return }
		let entries = children(b, stsd.lowerBound + 8..<stsd.upperBound)
		guard let e = entries.first else { return }
		let v = Array(b[e.data])
		var fourcc = e.type
		var kids: [Box] = []

		/// Boxes that follow the fixed part of the sample entry.
		func sub(_ from: Int) {
			if v.count > from { kids = children(v, from..<v.count) }
		}
		func kid(_ name: String) -> [UInt8]? {
			if let b = kids.first(where: { $0.type == name }) { return Array(v[b.data]) }
			// QuickTime wraps the codec boxes of sound entries in a "wave" box.
			guard let wave = kids.first(where: { $0.type == "wave" }) else { return nil }
			return children(v, wave.data).first { $0.type == name }.map { Array(v[$0.data]) }
		}

		switch handler {
		case "vide":
			guard v.count >= 78 else { return }
			t.width = Int(v[24]) << 8 | Int(v[25])
			t.height = Int(v[26]) << 8 | Int(v[27])
			sub(78)
			if fourcc == "encv", let f = kid("sinf").flatMap({ frma($0) }) { fourcc = f }
			t.codec = videoCodec(fourcc, esds: kid("esds"))
			t.codecPrivate = kid("avcC") ?? kid("hvcC") ?? kid("av1C") ?? kid("vpcC") ?? kid("esds").flatMap { decoderConfig($0)?.specific } ?? []
			if let c = kid("colr"), c.count >= 11, String(decoding: c[0..<4], as: UTF8.self) == "nclx" {
				t.colour = MediaTrack.Colour(primaries: Int(c[4]) << 8 | Int(c[5]), transfer: Int(c[6]) << 8 | Int(c[7]),
				                             matrix: Int(c[8]) << 8 | Int(c[9]), fullRange: c[10] & 0x80 != 0)
			}
			if let c = kid("dvcC") ?? kid("dvvC"), c.count >= 4 { t.dolbyVisionProfile = Int(c[2] >> 1) }
			if (t.colour?.transfer ?? 2) <= 2, let c = ElementaryParams.colour(codec: t.codec, config: t.codecPrivate), c.transfer > 2 { t.colour = c }
			switch t.codec {
			case "h264": t.pixFmt = VideoParams.avcC(t.codecPrivate) ?? "yuv420p"
			case "hevc": t.pixFmt = VideoParams.hvcC(t.codecPrivate) ?? "yuv420p"
			case "av1": t.pixFmt = VideoParams.av1C(t.codecPrivate) ?? "yuv420p"
			case "vp9": t.pixFmt = vpcC(t.codecPrivate)
			default: t.pixFmt = "yuv420p"
			}
		case "soun":
			guard v.count >= 28 else { return }
			let version = Int(v[8]) << 8 | Int(v[9])
			var channels = Int(v[16]) << 8 | Int(v[17])
			t.sampleRate = (Int(v[24]) << 8 | Int(v[25]))
			sub(version == 1 ? 44 : version == 2 ? 64 : 28)
			if fourcc == "enca", let f = kid("sinf").flatMap({ frma($0) }) { fourcc = f }
			t.codec = audioCodec(fourcc, esds: kid("esds"))
			if let n = audioChannels(t.codec, esds: kid("esds"), dac3: kid("dac3"), dec3: kid("dec3")) { channels = n }
			t.codecPrivate = (kid("esds").flatMap { decoderConfig($0)?.specific } ?? kid("dOps") ?? kid("dfLa") ?? kid("alac") ?? [])
			t.channels = channels > 0 ? channels : nil
		default:
			t.codec = ["tx3g": "mov_text", "text": "mov_text", "wvtt": "webvtt", "c608": "eia_608", "stpp": "ttml"][fourcc] ?? fourcc
		}
	}

	private static func frma(_ sinf: [UInt8]) -> String? {
		children(sinf, 0..<sinf.count).first { $0.type == "frma" }.map { String(decoding: sinf[$0.data].prefix(4), as: UTF8.self) }
	}

	private static func vpcC(_ b: [UInt8]) -> String {
		// version/flags, profile, level, bitDepth(4)+chroma(3)+fullRange(1)
		guard b.count >= 7 else { return "yuv420p" }
		let depth = Int(b[6] >> 4), chroma = Int(b[6] >> 1) & 7
		return VideoParams.pixFmt(chroma: chroma == 3 ? 3 : chroma == 2 ? 2 : 1, depth: depth)
	}

	private static func videoCodec(_ f: String, esds: [UInt8]?) -> String {
		switch f {
		case "avc1", "avc3", "avc2", "avc4": return "h264"
		case "hvc1", "hev1", "dvh1", "dvhe": return "hevc"
		case "av01": return "av1"
		case "vp09": return "vp9"
		case "vp08": return "vp8"
		case "mjpg", "jpeg", "mjpa", "mjpb": return "mjpeg"
		case "apcn", "apch", "apcs", "apco", "ap4h", "ap4x": return "prores"
		case "png ": return "png"
		case "mp4v": return esds.flatMap { objectType($0) }.map { $0 == 0x20 ? "mpeg4" : $0 == 0x6A ? "mpeg1video" : (0x60...0x65).contains($0) ? "mpeg2video" : $0 == 0x6C ? "mjpeg" : "mpeg4" } ?? "mpeg4"
		case "mp2v", "mpg2", "m2v1", "hdv1", "hdv2", "xdv1": return "mpeg2video"
		case "s263", "h263": return "h263"
		case "SVQ3": return "svq3"
		case "XVID", "DIVX", "DX50": return "mpeg4"
		default: return f.trimmingCharacters(in: .whitespaces)
		}
	}

	private static func audioCodec(_ f: String, esds: [UInt8]?) -> String {
		switch f {
		case "mp4a":
			guard let oti = esds.flatMap({ objectType($0) }) else { return "aac" }
			switch oti {
			case 0x69, 0x6B: return "mp3"
			case 0xA5: return "ac3"
			case 0xA6: return "eac3"
			case 0xA9, 0xAA, 0xAB, 0xAC: return "dts"
			case 0xDD: return "vorbis"
			case 0xE1: return "qcelp"
			default: return "aac"
			}
		case ".mp3", "mp3 ": return "mp3"
		case "ac-3": return "ac3"
		case "ec-3": return "eac3"
		case "alac": return "alac"
		case "fLaC": return "flac"
		case "Opus": return "opus"
		case "sowt": return "pcm_s16le"
		case "twos": return "pcm_s16be"
		case "in24": return "pcm_s24be"
		case "in32": return "pcm_s32be"
		case "fl32": return "pcm_f32be"
		case "fl64": return "pcm_f64be"
		case "raw ": return "pcm_u8"
		case "samr": return "amr_nb"
		case "sawb": return "amr_wb"
		case "dtsc", "dtsh", "dtse", "dtsl": return "dts"
		default: return f.trimmingCharacters(in: .whitespaces)
		}
	}

	/// Variable-length size of an MPEG-4 descriptor.
	private static func descriptor(_ c: inout Cursor) -> (tag: Int, size: Int)? {
		guard let tag = try? c.u8() else { return nil }
		var size = 0
		for _ in 0..<4 {
			guard let x = try? c.u8() else { return nil }
			size = size << 7 | x & 0x7F
			if x & 0x80 == 0 { break }
		}
		return (tag, size)
	}

	/// The decoder config of an esds box: object type indication and the decoder specific info.
	private static func decoderConfig(_ esds: [UInt8]) -> (oti: Int, specific: [UInt8])? {
		var c = Cursor(esds, from: 4)
		guard let es = descriptor(&c), es.tag == 3, (try? c.skip(2)) != nil, let flags = try? c.u8() else { return nil }
		if flags & 0x80 != 0 { try? c.skip(2) }
		if flags & 0x40 != 0, let n = try? c.u8() { try? c.skip(n) }
		if flags & 0x20 != 0 { try? c.skip(2) }
		guard let dc = descriptor(&c), dc.tag == 4, let oti = try? c.u8(), (try? c.skip(12)) != nil else { return nil }
		var specific: [UInt8] = []
		if let d = descriptor(&c), d.tag == 5 { specific = (try? c.take(min(d.size, c.remaining))) ?? [] }
		return (oti, specific)
	}

	private static func objectType(_ esds: [UInt8]) -> Int? { decoderConfig(esds)?.oti }

	private static let aacChannels = [0, 1, 2, 3, 4, 5, 6, 8]

	private static func audioChannels(_ codec: String, esds: [UInt8]?, dac3: [UInt8]?, dec3: [UInt8]?) -> Int? {
		switch codec {
		case "aac":
			guard let asc = esds.flatMap({ decoderConfig($0) })?.specific, asc.count >= 2 else { return nil }
			var r = BitReader(nal: asc)
			var type = r.bits(5)
			if type == 31 { type = 32 + r.bits(6) }
			if r.bits(4) == 15 { _ = r.bits(24) }
			let cfg = r.bits(4)
			return cfg > 0 && cfg < aacChannels.count ? aacChannels[cfg] : nil
		case "ac3":
			guard let d = dac3, d.count >= 3 else { return nil }
			return ElementaryParams.ac3Channels(acmod: Int(d[1] >> 3), lfe: Int(d[1] >> 2) & 1)
		case "eac3":
			guard let d = dec3, d.count >= 5 else { return nil }
			return ElementaryParams.ac3Channels(acmod: Int(d[3] >> 1), lfe: Int(d[3]) & 1)
		default:
			return nil
		}
	}

	// MARK: Tags

	private static let keys: [String: String] = [
		"\u{A9}nam": "title", "\u{A9}ART": "artist", "aART": "album_artist", "\u{A9}alb": "album", "\u{A9}gen": "genre", "\u{A9}day": "date",
		"\u{A9}wrt": "composer", "\u{A9}cmt": "comment", "\u{A9}too": "encoder", "\u{A9}grp": "grouping", "desc": "description", "cprt": "copyright",
	]

	private static func readTags(_ b: [UInt8], _ box: Box, depth: Int = 0, into tags: inout [String: String], picture tracks: inout [MediaTrack]) {
		var range = box.data
		if box.type == "meta" {
			// A full box in MP4, a plain one in QuickTime.
			guard range.count > 12 else { return }
			range = String(decoding: b[range.lowerBound + 4..<range.lowerBound + 8], as: UTF8.self) == "hdlr" ? range : range.lowerBound + 4..<range.upperBound
		}
		for c in children(b, range) {
			if c.type == "meta", depth < 4 { readTags(b, c, depth: depth + 1, into: &tags, picture: &tracks) }
			guard c.type == "ilst" else { continue }
			for item in children(b, c.data) {
				for d in children(b, item.data) where d.type == "data" {
					let v = Array(b[d.data])
					guard v.count >= 8 else { continue }
					let kind = Int(v[3]), payload = Array(v[8...])
					if item.type == "covr" {
						if !tracks.contains(where: { $0.attachedPicture }) {
							tracks.append(MediaTrack(kind: .video, codec: kind == 14 ? "png" : "mjpeg", attachedPicture: true))
						}
					} else if let key = keys[item.type], kind == 1 {
						tags[key] = String(decoding: payload, as: UTF8.self)
					} else if item.type == "trkn" || item.type == "disk", payload.count >= 6 {
						let n = Int(payload[2]) << 8 | Int(payload[3]), total = Int(payload[4]) << 8 | Int(payload[5])
						if n > 0 { tags[item.type == "trkn" ? "track" : "disc"] = total > 0 ? "\(n)/\(total)" : "\(n)" }
					}
				}
			}
		}
	}
}
