import Foundation

/// AVI, MPEG program streams (MPG, VOB) and ASF (WMV, WMA): enough to list a file and decide whether the TV plays it.
nonisolated enum LegacyContainers {
	// MARK: AVI

	static func sniffAVI(_ head: [UInt8]) -> Bool {
		head.count >= 12 && String(decoding: head[0..<4], as: UTF8.self) == "RIFF" && String(decoding: head[8..<12], as: UTF8.self) == "AVI "
	}

	/// RIFF chunks in b[range]; a LIST yields its type as id ("LIST:hdrl") and the data after the type.
	private static func riff(_ b: [UInt8], _ range: Range<Int>) -> [(id: String, data: Range<Int>)] {
		var out: [(String, Range<Int>)] = []
		var p = range.lowerBound
		while p + 8 <= range.upperBound {
			let id = String(decoding: b[p..<p + 4], as: UTF8.self)
			let size = Int(Array(b[p + 4..<p + 8].reversed()).bigEndian)
			let start = p + 8
			guard size >= 0, start + size <= range.upperBound else { break }
			if id == "LIST", size >= 4 {
				out.append(("LIST:" + String(decoding: b[start..<start + 4], as: UTF8.self), start + 4..<start + size))
			} else {
				out.append((id, start..<start + size))
			}
			p = start + size + (size & 1)
		}
		return out
	}

	static func probeAVI(_ src: ByteSource) throws -> MediaFile {
		var file = MediaFile(container: "avi")
		let head = try src.read(0, min(Int(src.size), 1 << 20))
		var seconds = 0.0
		for top in riff(head, 12..<head.count) where top.id == "LIST:hdrl" {
			var number = 0
			for s in riff(head, top.data) where s.id == "LIST:strl" {
				var (track, secs) = stream(head, s.data)
				track.id = number
				number += 1
				if track.kind != .other { file.tracks.append(track) }
				seconds = max(seconds, secs)
			}
		}
		guard !file.tracks.isEmpty else { throw ContainerError.invalid("no streams") }
		if seconds > 0 { file.durationMs = Int(seconds * 1000) }
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		return file
	}

	private static func stream(_ b: [UInt8], _ range: Range<Int>) -> (MediaTrack, Double) {
		var t = MediaTrack()
		var scale = 1, rate = 0, length = 0, type = "", handler = ""
		for c in riff(b, range) {
			let d = Array(b[c.data])
			if c.id == "strh", d.count >= 40 {
				type = String(decoding: d[0..<4], as: UTF8.self)
				handler = String(decoding: d[4..<8], as: UTF8.self)
				scale = max(Int(Array(d[20..<24].reversed()).bigEndian), 1)
				rate = Int(Array(d[24..<28].reversed()).bigEndian)
				length = Int(Array(d[32..<36].reversed()).bigEndian)
				// Times of the samples count in 1/rate seconds, a sample lasting scale of them.
				t.timescale = max(rate, 1)
				t.defaultDuration = rate > 0 ? Int64(scale) * 1_000_000_000 / Int64(rate) : nil
				t.sampleSize = d.count >= 48 ? Int(Array(d[44..<48].reversed()).bigEndian) : 0
			} else if c.id == "strf" {
				if type == "vids", d.count >= 20 {
					t.kind = .video
					t.width = Int(Array(d[4..<8].reversed()).bigEndian)
					t.height = abs(Int(Int32(truncatingIfNeeded: Array(d[8..<12].reversed()).bigEndian)))
					var fourcc = Array(d[16..<20])
					if fourcc.allSatisfy({ $0 == 0 }) { fourcc = Array(handler.utf8) }
					t.codec = CodecNames.videoFourCC(fourcc)
					t.pixFmt = "yuv420p"
				} else if type == "auds", d.count >= 16 {
					t.kind = .audio
					t.channels = Int(d[2]) | Int(d[3]) << 8
					t.sampleRate = Int(Array(d[4..<8].reversed()).bigEndian)
					t.codec = CodecNames.waveFormat(Int(d[0]) | Int(d[1]) << 8, d, Int(d[14]) | Int(d[15]) << 8)
				} else if type == "txts" {
					t.kind = .subtitle
					t.codec = "subrip"
				}
			}
		}
		return (t, rate > 0 ? Double(length) * Double(scale) / Double(rate) : 0)
	}

	// MARK: MPEG program stream

	static func sniffPS(_ head: [UInt8]) -> Bool { head.count >= 4 && head[0] == 0 && head[1] == 0 && head[2] == 1 && (head[3] == 0xBA || head[3] == 0xB3) }

	static func probePS(_ src: ByteSource) throws -> MediaFile {
		let data = try src.read(0, min(Int(src.size), 4 << 20))
		var video: [UInt8] = [], audio: [Int: [UInt8]] = [:]
		var order: [Int] = []
		var firstPTS: Int?
		var p = 0
		while p + 9 < data.count {
			guard data[p] == 0, data[p + 1] == 0, data[p + 2] == 1 else { p += 1; continue }
			let id = Int(data[p + 3])
			if id == 0xBA {
				p += data[p + 4] >> 6 == 1 ? 14 + Int(data[p + 13] & 7) : 12
				continue
			}
			guard id >= 0xBB, id != 0xFF, p + 6 < data.count else { p += 4; continue }
			let len = Int(data[p + 4]) << 8 | Int(data[p + 5])
			guard id == 0xBD || (0xC0...0xEF).contains(id) else { p += 6 + len; continue }
			let end = min(p + 6 + len, data.count)
			guard let h = pesHeader(data, p, end) else { p += 6 + len; continue }
			if firstPTS == nil { firstPTS = h.pts }
			var start = h.payload
			var key = id
			if id == 0xBD, start < end {
				key = 0x100 | Int(data[start]) // substream
				start += data[start] >= 0xA0 && data[start] <= 0xA7 ? 7 : data[start] >= 0x80 && data[start] <= 0x8F ? 4 : 1
			}
			if start < end {
				if (0xE0...0xEF).contains(id) { if video.count < 1 << 20 { video += data[start..<end] } } else {
					if audio[key] == nil { order.append(key) }
					if audio[key, default: []].count < 64 << 10 { audio[key, default: []] += data[start..<end] }
				}
				if (0xE0...0xEF).contains(id), !order.contains(id) { order.append(id) }
			}
			p += 6 + len
		}
		var file = MediaFile(container: "mpeg")
		for key in order {
			var t = MediaTrack(id: key)
			if (0xE0...0xEF).contains(key) {
				t.kind = .video
				let isMPEG2 = video.indices.dropLast(4).contains { video[$0] == 0 && video[$0 + 1] == 0 && video[$0 + 2] == 1 && video[$0 + 3] == 0xB5 }
				t.codec = isMPEG2 ? "mpeg2video" : "mpeg1video"
				if let v = ElementaryParams.mpeg2(video) { (t.width, t.height, t.pixFmt) = (v.width, v.height, v.pixFmt) }
			} else if (0xC0...0xDF).contains(key), let b = audio[key] {
				t.kind = .audio
				let a = ElementaryParams.mpegAudio(b)
				t.codec = a?.codec ?? "mp2"
				t.channels = a?.channels
			} else if (0x180...0x187).contains(key), let b = audio[key] {
				t.kind = .audio
				t.codec = "ac3"
				t.channels = ElementaryParams.ac3Channels(b, enhanced: false)
			} else if (0x188...0x18F).contains(key), let b = audio[key] {
				t.kind = .audio
				t.codec = "dts"
				t.channels = ElementaryParams.dtsChannels(b)
			} else if (0x1A0...0x1A7).contains(key) {
				t.kind = .audio
				t.codec = "pcm_dvd"
			} else if (0x120...0x13F).contains(key) {
				t.kind = .subtitle
				t.codec = "dvd_subtitle"
			} else {
				continue
			}
			t.timescale = 90_000 // the times of PES packets
			file.tracks.append(t)
		}
		guard !file.tracks.isEmpty else { throw ContainerError.invalid("no streams") }
		if let first = firstPTS, let last = try lastPTS(src, frame: frameTicks(video)) {
			let d = (last - first + (1 << 33)) % (1 << 33)
			if d > 0 { file.durationMs = d * 1000 / 90_000 }
		}
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		return file
	}

	/// Start of the payload and the PTS of a PES packet, in both the MPEG-1 and MPEG-2 header layouts.
	private static func pesHeader(_ b: [UInt8], _ p: Int, _ end: Int) -> (payload: Int, pts: Int?)? {
		var i = p + 6
		guard i < end else { return nil }
		if b[i] >> 6 == 2 {
			guard i + 3 <= end else { return nil }
			let payload = i + 3 + Int(b[i + 2])
			let stamp = b[i + 1] & 0x80 != 0 && i + 8 <= end ? pts(b, i + 3) : nil
			return payload <= end ? (payload, stamp) : nil
		}
		while i < end, b[i] == 0xFF { i += 1 }
		if i < end, b[i] & 0xC0 == 0x40 { i += 2 }
		guard i < end else { return nil }
		switch b[i] >> 4 {
		case 2: return i + 5 <= end ? (i + 5, pts(b, i)) : nil
		case 3: return i + 10 <= end ? (i + 10, pts(b, i)) : nil
		default: return (i + 1, nil)
		}
	}

	private static func pts(_ b: [UInt8], _ i: Int) -> Int {
		Int(b[i] >> 1 & 7) << 30 | Int(b[i + 1]) << 22 | Int(b[i + 2] >> 1) << 15 | Int(b[i + 3]) << 7 | Int(b[i + 4] >> 1)
	}

	/// Length of one video frame in 90 kHz ticks, from the sequence header.
	private static func frameTicks(_ video: [UInt8]) -> Int {
		var i = 0
		while i + 8 < video.count {
			if video[i] == 0, video[i + 1] == 0, video[i + 2] == 1, video[i + 3] == 0xB3 {
				let code = Int(video[i + 7] & 15)
				let rates = [0, 23.976, 24, 25, 29.97, 30, 50, 59.94, 60]
				return code > 0 && code < rates.count ? Int(90_000 / rates[code]) : 0
			}
			i += 1
		}
		return 0
	}

	private static func lastPTS(_ src: ByteSource, frame: Int) throws -> Int? {
		let b = try src.read(max(src.size - (1 << 20), 0), 1 << 20)
		var last: Int?
		var lastVideo: Int?
		var i = 0
		while i + 14 < b.count {
			if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1, b[i + 3] >= 0xC0, b[i + 3] != 0xFF {
				let end = min(i + 6 + (Int(b[i + 4]) << 8 | Int(b[i + 5])), b.count)
				if let h = pesHeader(b, i, end), let t = h.pts {
					last = t
					if b[i + 3] >= 0xE0 { lastVideo = t }
				}
			}
			i += 1
		}
		if let v = lastVideo, let l = last { return max(v + frame, l) }
		return last
	}

	// MARK: ASF

	private static let asfHeader: [UInt8] = [0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11, 0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C]
	private static let asfFileProps: [UInt8] = [0xA1, 0xDC, 0xAB, 0x8C, 0x47, 0xA9, 0xCF, 0x11, 0x8E, 0xE4, 0x00, 0xC0, 0x0C, 0x20, 0x53, 0x65]
	private static let asfStreamProps: [UInt8] = [0x91, 0x07, 0xDC, 0xB7, 0xB7, 0xA9, 0xCF, 0x11, 0x8E, 0xE6, 0x00, 0xC0, 0x0C, 0x20, 0x53, 0x65]
	private static let asfAudio: [UInt8] = [0x40, 0x9E, 0x69, 0xF8, 0x4D, 0x5B, 0xCF, 0x11, 0xA8, 0xFD, 0x00, 0x80, 0x5F, 0x5C, 0x44, 0x2B]
	private static let asfVideo: [UInt8] = [0xC0, 0xEF, 0x19, 0xBC, 0x4D, 0x5B, 0xCF, 0x11, 0xA8, 0xFD, 0x00, 0x80, 0x5F, 0x5C, 0x44, 0x2B]
	private static let asfContent: [UInt8] = [0x33, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11, 0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C]

	static func sniffASF(_ head: [UInt8]) -> Bool { head.count >= 16 && Array(head[0..<16]) == asfHeader }

	static func probeASF(_ src: ByteSource) throws -> MediaFile {
		let b = try src.read(0, min(Int(src.size), 4 << 20))
		var c = Cursor(b, from: 16)
		let size = Int(clamping: try c.le(8))
		try c.skip(6)
		var file = MediaFile(container: "asf")
		var duration100ns = 0, preroll = 0
		let end = min(size, b.count)
		while c.pos + 24 <= end {
			let guid = try c.take(16)
			let n = Int(clamping: try c.le(8))
			guard n >= 24, c.pos - 24 + n <= b.count else { break }
			let next = c.pos - 24 + n
			if guid == asfFileProps, n >= 24 + 80 {
				try c.skip(16 + 8 + 8 + 8) // file id, size, creation date, packet count
				duration100ns = Int(clamping: try c.le(8))
				try c.skip(8)
				preroll = Int(clamping: try c.le(8))
			} else if guid == asfStreamProps, n >= 24 + 54 {
				let type = try c.take(16)
				try c.skip(16 + 8)
				let tsLen = Int(try c.le(4)), _ = try c.le(4)
				let number = Int(try c.le(2)) & 0x7F
				try c.skip(4)
				let data = try c.take(min(tsLen, c.remaining))
				var t = MediaTrack(id: number)
				if type == asfAudio, data.count >= 16 {
					t.kind = .audio
					t.channels = Int(data[2]) | Int(data[3]) << 8
					t.sampleRate = Int(Array(data[4..<8]).reversed().bigEndian)
					t.codec = CodecNames.waveFormat(Int(data[0]) | Int(data[1]) << 8, data, Int(data[14]) | Int(data[15]) << 8)
				} else if type == asfVideo, data.count >= 11 + 20 {
					t.kind = .video
					let bmp = Array(data[11...])
					if bmp.count >= 20 {
						t.width = Int(Array(bmp[4..<8]).reversed().bigEndian)
						t.height = abs(Int(Int32(truncatingIfNeeded: Array(bmp[8..<12]).reversed().bigEndian)))
						t.codec = CodecNames.videoFourCC(Array(bmp[16..<20]))
						t.pixFmt = "yuv420p"
					}
				}
				if t.kind != .other { file.tracks.append(t) }
			} else if guid == asfContent, n >= 24 + 10 {
				let lens = try (0..<5).map { _ in try c.u16le() }
				let strings = try lens.map { l in utf16le(try c.take(min(l, c.remaining))) }
				if let t = strings.first, !t.isEmpty { file.tags["title"] = t }
				if strings.count > 1, !strings[1].isEmpty { file.tags["artist"] = strings[1] }
			}
			c.pos = next
		}
		guard !file.tracks.isEmpty else { throw ContainerError.invalid("no streams") }
		let ms = duration100ns / 10_000 - preroll
		if ms > 0 { file.durationMs = ms }
		file.bitrate = MediaFile.bitrate(size: src.size, durationMs: file.durationMs)
		return file
	}

	private static func utf16le(_ b: [UInt8]) -> String {
		var units: [UInt16] = []
		var i = 0
		while i + 1 < b.count {
			units.append(UInt16(b[i + 1]) << 8 | UInt16(b[i]))
			i += 2
		}
		return String(decoding: units.prefix { $0 != 0 }, as: UTF16.self)
	}
}
