import Foundation

/// Plain audio files: MP3, FLAC, Ogg (Vorbis, Opus), WAV and ADTS AAC.
nonisolated enum AudioFiles {
	// MARK: MP3

	private static let bitrates1 = [
		[0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
		[0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
		[0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
	]
	private static let bitrates2 = [
		[0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
		[0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
		[0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
	]

	static func sniffMP3(_ head: [UInt8]) -> Bool {
		if head.count >= 3, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 { return true }
		return head.count >= 4 && head[0] == 0xFF && head[1] & 0xE0 == 0xE0 && head[1] & 0x06 != 0 && head[1] & 0x18 != 0x08 && head[2] >> 4 != 0xF
	}

	static func probeMP3(_ src: ByteSource) throws -> MediaFile {
		var file = MediaFile(container: "mp3")
		var start = 0
		var picture = false
		if let t = try ID3.read(src) {
			file.tags = t.tags
			picture = t.hasPicture
			start = t.length
		}
		if let v1 = try ID3.readV1(src) {
			for (k, v) in v1.tags where file.tags[k] == nil { file.tags[k] = v }
		}
		// First valid frame header: three in a row agree.
		let b = try src.read(Int64(start), 256 << 10)
		var i = 0
		var found: (version: Int, layer: Int, bitrate: Int, rate: Int, channels: Int, pos: Int)?
		while i + 4 < b.count, found == nil {
			defer { i += 1 }
			guard b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0 else { continue }
			let v = Int(b[i + 1] >> 3) & 3, l = Int(b[i + 1] >> 1) & 3
			let br = Int(b[i + 2] >> 4), sr = Int(b[i + 2] >> 2) & 3
			guard v != 1, l != 0, br != 0, br != 15, sr != 3 else { continue }
			let layer = 4 - l
			let rates = [44100, 48000, 32000]
			let rate = rates[sr] / (v == 3 ? 1 : v == 2 ? 2 : 4)
			let table = v == 3 ? bitrates1 : bitrates2
			let kbps = table[layer == 1 ? 0 : layer == 2 ? 1 : 2][br]
			let pad = Int(b[i + 2] >> 1) & 1
			let len = layer == 1 ? (12 * kbps * 1000 / rate + pad) * 4 : (layer == 3 && v != 3 ? 72 : 144) * kbps * 1000 / rate + pad
			// The next header follows right after.
			guard len > 4, i + len + 2 < b.count, b[i + len] == 0xFF, b[i + len + 1] & 0xE0 == 0xE0 else { continue }
			found = (v, layer, kbps * 1000, rate, b[i + 3] >> 6 == 3 ? 1 : 2, i)
		}
		guard let f = found else { throw ContainerError.invalid("no audio frame") }
		let samples = f.layer == 1 ? 384 : f.layer == 3 && f.version != 3 ? 576 : 1152
		let side = f.version == 3 ? (f.channels == 1 ? 17 : 32) : (f.channels == 1 ? 9 : 17)
		let xing = f.pos + 4 + side
		var frames: Int?
		var gapless = 0 // encoder delay and padding, which ffmpeg leaves out of the duration
		if xing + 12 < b.count, ["Xing", "Info"].contains(String(decoding: b[xing..<xing + 4], as: UTF8.self)), b[xing + 7] & 1 != 0 {
			let flags = b[xing + 7]
			frames = Int(Array(b[xing + 8..<xing + 12]).bigEndian)
			let tag = xing + 8 + (flags & 1 != 0 ? 4 : 0) + (flags & 2 != 0 ? 4 : 0) + (flags & 4 != 0 ? 100 : 0) + (flags & 8 != 0 ? 4 : 0)
			if tag + 24 < b.count, ["LAME", "Lavf", "Lavc"].contains(String(decoding: b[tag..<tag + 4], as: UTF8.self)) {
				let v = Int(b[tag + 21]) << 16 | Int(b[tag + 22]) << 8 | Int(b[tag + 23])
				gapless = (v >> 12) + (v & 4095)
			}
		} else if f.pos + 36 + 18 < b.count, String(decoding: b[f.pos + 36..<f.pos + 40], as: UTF8.self) == "VBRI" {
			frames = Int(Array(b[f.pos + 14 + 36..<f.pos + 18 + 36]).bigEndian)
		}
		if let frames, frames > 0 {
			file.durationMs = max(frames * samples - gapless, 0) * 1000 / f.rate
		} else {
			// Without a frame count ffmpeg divides the file after the ID3v2 tag by the bit rate.
			file.durationMs = Int((src.size - Int64(start)) * 8000 / Int64(f.bitrate))
		}
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		file.tracks = [MediaTrack(id: 0, kind: .audio, codec: f.layer == 3 ? "mp3" : f.layer == 2 ? "mp2" : "mp1", channels: f.channels, sampleRate: f.rate)]
		if picture { file.tracks.append(MediaTrack(id: 1, kind: .video, codec: "mjpeg", attachedPicture: true)) }
		return file
	}

	// MARK: FLAC

	static func sniffFLAC(_ head: [UInt8]) -> Bool { head.count >= 4 && head[0] == 0x66 && head[1] == 0x4C && head[2] == 0x61 && head[3] == 0x43 }

	static func probeFLAC(_ src: ByteSource, at base: Int64 = 0) throws -> MediaFile {
		var file = MediaFile(container: "flac")
		var p = base + 4
		var track = MediaTrack(id: 0, kind: .audio, codec: "flac")
		var picture = false
		while true {
			let h = try src.read(p, 4)
			guard h.count == 4 else { break }
			let last = h[0] & 0x80 != 0, type = Int(h[0] & 0x7F)
			let len = Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
			p += 4
			if type == 0, len >= 18 {
				let b = try src.readExactly(p, len)
				let rate = Int(b[10]) << 12 | Int(b[11]) << 4 | Int(b[12] >> 4)
				track.channels = Int(b[12] >> 1 & 7) + 1
				track.sampleRate = rate
				track.codecPrivate = Array("fLaC".utf8) + [0x80, 0, 0, 34] + Array(b[0..<34])
				let total = Int(b[13] & 15) << 32 | Int(b[14]) << 24 | Int(b[15]) << 16 | Int(b[16]) << 8 | Int(b[17])
				if rate > 0, total > 0 { file.durationMs = total * 1000 / rate }
			} else if type == 4, len <= 8 << 20 {
				vorbisComments(try src.readExactly(p, len), into: &file.tags, picture: &picture)
			} else if type == 6 {
				picture = true
			}
			p += Int64(len)
			if last || p >= src.size { break }
		}
		file.bitrate = MediaFile.bitrate(size: src.size - base, durationMs: file.durationMs)
		file.tracks = [track]
		if picture { file.tracks.append(MediaTrack(id: 1, kind: .video, codec: "mjpeg", attachedPicture: true)) }
		return file
	}

	/// Vorbis comment block: vendor, then "KEY=value" entries. Keys are lowercased.
	static func vorbisComments(_ b: [UInt8], into tags: inout [String: String], picture: inout Bool) {
		var c = Cursor(b)
		guard let vendor = try? c.u32le(), (try? c.skip(vendor)) != nil, let count = try? c.u32le() else { return }
		for _ in 0..<min(count, 10_000) {
			guard let n = try? c.u32le(), let raw = try? c.take(n) else { return }
			let s = String(decoding: raw, as: UTF8.self)
			guard let eq = s.firstIndex(of: "=") else { continue }
			var key = s[..<eq].lowercased()
			let value = String(s[s.index(after: eq)...])
			// ffprobe's names, which the library reads.
			key = ["albumartist": "album_artist", "tracknumber": "track", "discnumber": "disc"][key] ?? key
			if key == "metadata_block_picture" { picture = true } else if !value.isEmpty, tags[key] == nil { tags[key] = value }
		}
	}

	// MARK: Ogg

	static func sniffOgg(_ head: [UInt8]) -> Bool { head.count >= 4 && head[0] == 0x4F && head[1] == 0x67 && head[2] == 0x67 && head[3] == 0x53 }

	static func probeOgg(_ src: ByteSource) throws -> MediaFile {
		// Collect the first packets across pages.
		var packets: [[UInt8]] = []
		var cur: [UInt8] = []
		var p: Int64 = 0
		var pages = 0
		while packets.count < 3, pages < 64 {
			pages += 1
			let h = try src.read(p, 27)
			guard h.count == 27, h[0] == 0x4F, h[1] == 0x67, h[2] == 0x67, h[3] == 0x53 else { break }
			let nseg = Int(h[26])
			let table = try src.readExactly(p + 27, nseg)
			var q = p + 27 + Int64(nseg)
			for seg in table {
				cur += try src.readExactly(q, Int(seg))
				q += Int64(seg)
				if seg < 255 {
					packets.append(cur)
					cur = []
				}
				if cur.count > 8 << 20 { throw ContainerError.invalid("packet too large") }
			}
			p = q
		}
		guard let id = packets.first else { throw ContainerError.invalid("no stream") }
		var file = MediaFile(container: "ogg")
		var track = MediaTrack(id: 0, kind: .audio)
		var picture = false
		var rate = 48000, preskip = 0
		if id.count >= 30, id.starts(with: [0x01] + Array("vorbis".utf8)) {
			track.codec = "vorbis"
			if packets.count > 2 {
				// The decoder wants all three headers, in Xiph lacing as Matroska stores them.
				func lace(_ n: Int) -> [UInt8] { [UInt8](repeating: 255, count: n / 255) + [UInt8(n % 255)] }
				track.codecPrivate = [2] + lace(packets[0].count) + lace(packets[1].count) + packets[0] + packets[1] + packets[2]
			}
			track.channels = Int(id[11])
			rate = Int(Array(id[12..<16].reversed()).bigEndian)
			track.sampleRate = rate
			if packets.count > 1, packets[1].count > 7 { vorbisComments(Array(packets[1].dropFirst(7)), into: &file.tags, picture: &picture) }
		} else if id.count >= 19, id.starts(with: Array("OpusHead".utf8)) {
			track.codec = "opus"
			track.codecPrivate = id
			track.channels = Int(id[9])
			preskip = Int(id[10]) | Int(id[11]) << 8
			track.sampleRate = 48000
			if packets.count > 1, packets[1].count > 8 { vorbisComments(Array(packets[1].dropFirst(8)), into: &file.tags, picture: &picture) }
		} else if id.starts(with: [0x7F] + Array("FLAC".utf8)) {
			track.codec = "flac"
			if id.count >= 38 {
				track.channels = Int(id[29] >> 1 & 7) + 1
				rate = Int(id[27]) << 12 | Int(id[28]) << 4 | Int(id[29] >> 4)
			}
		} else {
			throw ContainerError.unsupported
		}
		// Duration: granule position of the last page.
		let tail = try src.read(max(src.size - 65536, 0), 65536)
		var granule: Int64?
		var i = tail.count - 27
		while i >= 0 {
			if tail[i] == 0x4F, tail[i + 1] == 0x67, tail[i + 2] == 0x67, tail[i + 3] == 0x53 {
				let g = Int64(bitPattern: Array(tail[i + 6..<i + 14].reversed()).bigEndian)
				if g >= 0 { granule = g; break }
			}
			i -= 1
		}
		if let g = granule, rate > 0 { file.durationMs = Int((g - Int64(preskip)) * 1000 / Int64(rate)) }
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		file.tracks = [track]
		if picture { file.tracks.append(MediaTrack(id: 1, kind: .video, codec: "mjpeg", attachedPicture: true)) }
		return file
	}

	// MARK: WAV

	static func sniffWAV(_ head: [UInt8]) -> Bool {
		head.count >= 12 && String(decoding: head[0..<4], as: UTF8.self) == "RIFF" && String(decoding: head[8..<12], as: UTF8.self) == "WAVE"
	}

	static func probeWAV(_ src: ByteSource) throws -> MediaFile {
		var file = MediaFile(container: "wav")
		var p: Int64 = 12
		var track = MediaTrack(id: 0, kind: .audio)
		var byteRate = 0, dataSize: Int64?
		var depth = 16
		let info: [String: String] = ["INAM": "title", "IART": "artist", "IPRD": "album", "ICRD": "date", "IGNR": "genre", "ITRK": "track", "ICMT": "comment", "ISFT": "encoder"]
		while p + 8 <= src.size {
			let h = try src.readExactly(p, 8)
			let id = String(decoding: h[0..<4], as: UTF8.self), size = Int64(Array(h[4..<8].reversed()).bigEndian)
			let body = p + 8
			switch id {
			case "fmt " where size >= 16:
				let b = try src.readExactly(body, Int(min(size, 64)))
				var c = Cursor(b)
				let tag = try c.u16le()
				track.channels = try c.u16le()
				track.sampleRate = try c.u32le()
				byteRate = try c.u32le()
				_ = try c.u16le()
				depth = try c.u16le()
				track.codec = CodecNames.waveFormat(tag, b, depth)
			case "data":
				dataSize = min(size, src.size - body)
			case "LIST" where size >= 4 && size < 1 << 20:
				let b = try src.readExactly(body, Int(size))
				if String(decoding: b[0..<4], as: UTF8.self) == "INFO" {
					var c = Cursor(b, from: 4)
					while c.remaining >= 8 {
						let key = String(decoding: try c.take(4), as: UTF8.self), n = try c.u32le()
						let v = try c.take(min(n, c.remaining)).cString
						try? c.skip(n & 1)
						if let k = info[key], !v.isEmpty { file.tags[k] = v }
					}
				}
			default: break
			}
			p = body + size + (size & 1)
		}
		guard !track.codec.isEmpty else { throw ContainerError.invalid("no format chunk") }
		if let d = dataSize, byteRate > 0 { file.durationMs = Int(d * 1000 / Int64(byteRate)) }
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		file.tracks = [track]
		return file
	}

	// MARK: ADTS AAC

	static func sniffADTS(_ head: [UInt8]) -> Bool { head.count >= 7 && head[0] == 0xFF && head[1] & 0xF6 == 0xF0 }

	static func probeADTS(_ src: ByteSource) throws -> MediaFile {
		var file = MediaFile(container: "aac")
		var start = 0
		if let t = try ID3.read(src) {
			file.tags = t.tags
			start = t.length
		}
		let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
		var p = Int64(start)
		var frames = 0, rate = 0, channels = 0
		var buf: [UInt8] = []
		var bufStart = p
		while p + 7 <= src.size, frames < 5_000_000 {
			if p + 7 > bufStart + Int64(buf.count) || p < bufStart {
				buf = try src.read(p, 1 << 20)
				bufStart = p
				if buf.count < 7 { break }
			}
			let i = Int(p - bufStart)
			guard i + 7 <= buf.count, buf[i] == 0xFF, buf[i + 1] & 0xF6 == 0xF0 else { break }
			let len = Int(buf[i + 3] & 3) << 11 | Int(buf[i + 4]) << 3 | Int(buf[i + 5] >> 5)
			guard len >= 7 else { break }
			if frames == 0 {
				let idx = Int(buf[i + 2] >> 2) & 15
				guard idx < rates.count else { throw ContainerError.invalid("bad sample rate") }
				rate = rates[idx]
				let cfg = Int(buf[i + 2] & 1) << 2 | Int(buf[i + 3] >> 6)
				channels = [0, 1, 2, 3, 4, 5, 6, 8][min(cfg, 7)]
			}
			frames += 1
			p += Int64(len)
		}
		guard frames > 0, rate > 0 else { throw ContainerError.invalid("no frames") }
		file.durationMs = frames * 1024 * 1000 / rate
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		var t = MediaTrack(id: 0, kind: .audio, codec: "aac", channels: channels > 0 ? channels : nil, sampleRate: rate)
		if let first = try? src.read(Int64(start), 7), first.count == 7 {
			// AudioSpecificConfig: object type, rate index, channel configuration.
			let objectType = Int(first[2] >> 6) + 1, index = Int(first[2] >> 2) & 15, config = Int(first[2] & 1) << 2 | Int(first[3] >> 6)
			let v = objectType << 11 | index << 7 | config << 3
			t.codecPrivate = [UInt8(v >> 8), UInt8(v & 0xFF)]
		}
		file.tracks = [t]
		return file
	}
}
