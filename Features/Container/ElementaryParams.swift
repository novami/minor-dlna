import Foundation

/// Size, pixel format and channel layout read from the first bytes of an elementary stream,
/// for containers (MPEG-TS, MPEG-PS, AVI) that do not state them.
nonisolated enum ElementaryParams {
	/// Payloads of the NAL units of one type in an Annex B stream (header bytes included).
	static func nalUnits(_ b: [UInt8], hevc: Bool, type: Int, limit: Int = 2048) -> [[UInt8]] {
		var out: [[UInt8]] = []
		var i = 0
		var starts: [Int] = []
		while i + 3 < b.count {
			if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
				starts.append(i + 3)
				i += 3
			} else {
				i += 1
			}
		}
		for (n, s) in starts.enumerated() where s < b.count {
			let nalType = hevc ? Int(b[s] >> 1) & 0x3F : Int(b[s] & 0x1F)
			guard nalType == type else { continue }
			var e = n + 1 < starts.count ? starts[n + 1] - 3 : b.count
			while e > s, b[e - 1] == 0 { e -= 1 }
			out.append(Array(b[s..<min(e, s + limit)]))
		}
		return out
	}

	struct VideoSize {
		var width: Int
		var height: Int
		var pixFmt: String
	}

	// MARK: H.264

	static func h264(sps nal: [UInt8]) -> VideoSize? {
		guard nal.count > 4 else { return nil }
		var r = BitReader(nal: Array(nal.dropFirst()))
		let profile = r.bits(8)
		_ = r.bits(16)
		_ = r.ue()
		var chroma = 1, depth = 8
		if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
			chroma = r.ue()
			if chroma == 3 { _ = r.bits(1) }
			depth = r.ue() + 8
			_ = r.ue()
			_ = r.bits(1)
			if r.bits(1) == 1 {
				for i in 0..<(chroma != 3 ? 8 : 12) where r.bits(1) == 1 { skipScalingList(&r, i < 6 ? 16 : 64) }
			}
		}
		_ = r.ue()
		let pocType = r.ue()
		if pocType == 0 {
			_ = r.ue()
		} else if pocType == 1 {
			_ = r.bits(1)
			_ = r.se()
			_ = r.se()
			let n = r.ue()
			guard n < 256 else { return nil }
			for _ in 0..<n { _ = r.se() }
		}
		_ = r.ue()
		_ = r.bits(1)
		let wMbs = r.ue() + 1, hMaps = r.ue() + 1
		let frameMbsOnly = r.bits(1)
		if frameMbsOnly == 0 { _ = r.bits(1) }
		_ = r.bits(1)
		var crop = (0, 0, 0, 0)
		if r.bits(1) == 1 { crop = (r.ue(), r.ue(), r.ue(), r.ue()) }
		let unitX = chroma == 1 || chroma == 2 ? 2 : 1
		let unitY = (chroma == 1 ? 2 : 1) * (2 - frameMbsOnly)
		let w = wMbs * 16 - (crop.0 + crop.1) * unitX
		let h = hMaps * 16 * (2 - frameMbsOnly) - (crop.2 + crop.3) * unitY
		guard w > 0, h > 0, w < 20000, h < 20000 else { return nil }
		return VideoSize(width: w, height: h, pixFmt: VideoParams.pixFmt(chroma: min(chroma, 3), depth: min(depth, 14)))
	}

	private static func skipScalingList(_ r: inout BitReader, _ size: Int) {
		var last = 8, next = 8
		for _ in 0..<size {
			if next != 0 {
				next = (last + r.se() + 256) % 256
			}
			last = next == 0 ? last : next
		}
	}

	// MARK: HEVC

	static func hevc(sps nal: [UInt8]) -> VideoSize? {
		guard nal.count > 8 else { return nil }
		var r = BitReader(nal: Array(nal.dropFirst(2)))
		_ = r.bits(4)
		let subLayers = r.bits(3)
		_ = r.bits(1)
		_ = r.bits(96) // general profile, tier, level
		var profilePresent: [Bool] = [], levelPresent: [Bool] = []
		for _ in 0..<subLayers {
			profilePresent.append(r.bits(1) == 1)
			levelPresent.append(r.bits(1) == 1)
		}
		if subLayers > 0 { for _ in subLayers..<8 { _ = r.bits(2) } }
		for i in 0..<subLayers {
			if profilePresent[i] { _ = r.bits(88) }
			if levelPresent[i] { _ = r.bits(8) }
		}
		_ = r.ue()
		let chroma = r.ue()
		if chroma == 3 { _ = r.bits(1) }
		var w = r.ue(), h = r.ue()
		if r.bits(1) == 1 {
			let sx = chroma == 1 || chroma == 2 ? 2 : 1, sy = chroma == 1 ? 2 : 1
			let l = r.ue(), rr = r.ue(), t = r.ue(), b = r.ue()
			w -= (l + rr) * sx
			h -= (t + b) * sy
		}
		let depth = r.ue() + 8
		guard w > 0, h > 0, w < 20000, h < 20000, chroma <= 3 else { return nil }
		return VideoSize(width: w, height: h, pixFmt: VideoParams.pixFmt(chroma: chroma, depth: min(depth, 16)))
	}

	// MARK: Colour description (VUI)

	/// The colour description in the video usability information of an H.264 or HEVC stream, from the parameter
	/// sets of its configuration record.
	static func colour(codec: String, config: [UInt8]) -> MediaTrack.Colour? {
		if codec == "h264", config.count > 8, config[0] == 1, config[5] & 0x1F >= 1 {
			let n = Int(config[6]) << 8 | Int(config[7])
			guard n > 1, 8 + n <= config.count else { return nil }
			return h264Colour(sps: Array(config[8..<8 + n]))
		}
		if codec == "hevc", config.count > 23, config[0] == 1 {
			var c = Cursor(config, from: 22)
			guard let arrays = try? c.u8() else { return nil }
			for _ in 0..<arrays {
				guard let type = try? c.u8(), let count = try? c.u16() else { return nil }
				for _ in 0..<count {
					guard let n = try? c.u16(), let nal = try? c.take(n) else { return nil }
					if type & 0x3F == 33 { return hevcColour(sps: nal) }
				}
			}
		}
		return nil
	}

	private static func vui(_ r: inout BitReader) -> MediaTrack.Colour? {
		if r.bits(1) == 1, r.bits(8) == 255 { _ = r.bits(32) } // aspect ratio
		if r.bits(1) == 1 { _ = r.bits(1) } // overscan
		guard r.bits(1) == 1 else { return nil }
		_ = r.bits(3)
		let full = r.bits(1) == 1
		guard r.bits(1) == 1 else { return nil }
		return MediaTrack.Colour(primaries: r.bits(8), transfer: r.bits(8), matrix: r.bits(8), fullRange: full)
	}

	static func h264Colour(sps nal: [UInt8]) -> MediaTrack.Colour? {
		guard nal.count > 4 else { return nil }
		var r = BitReader(nal: Array(nal.dropFirst()))
		let profile = r.bits(8)
		_ = r.bits(16)
		_ = r.ue()
		var chroma = 1
		if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
			chroma = r.ue()
			if chroma == 3 { _ = r.bits(1) }
			_ = r.ue()
			_ = r.ue()
			_ = r.bits(1)
			if r.bits(1) == 1 {
				for i in 0..<(chroma != 3 ? 8 : 12) where r.bits(1) == 1 { skipScalingList(&r, i < 6 ? 16 : 64) }
			}
		}
		_ = r.ue()
		let pocType = r.ue()
		if pocType == 0 {
			_ = r.ue()
		} else if pocType == 1 {
			_ = r.bits(1)
			_ = r.se()
			_ = r.se()
			let n = r.ue()
			guard n < 256 else { return nil }
			for _ in 0..<n { _ = r.se() }
		}
		_ = r.ue()
		_ = r.bits(1)
		_ = r.ue()
		_ = r.ue()
		let frameMbsOnly = r.bits(1)
		if frameMbsOnly == 0 { _ = r.bits(1) }
		_ = r.bits(1)
		if r.bits(1) == 1 { for _ in 0..<4 { _ = r.ue() } }
		return r.bits(1) == 1 ? vui(&r) : nil
	}

	static func hevcColour(sps nal: [UInt8]) -> MediaTrack.Colour? {
		guard nal.count > 8 else { return nil }
		var r = BitReader(nal: Array(nal.dropFirst(2)))
		_ = r.bits(4)
		let subLayers = r.bits(3)
		_ = r.bits(1)
		_ = r.bits(96)
		var profilePresent: [Bool] = [], levelPresent: [Bool] = []
		for _ in 0..<subLayers {
			profilePresent.append(r.bits(1) == 1)
			levelPresent.append(r.bits(1) == 1)
		}
		if subLayers > 0 { for _ in subLayers..<8 { _ = r.bits(2) } }
		for i in 0..<subLayers {
			if profilePresent[i] { _ = r.bits(88) }
			if levelPresent[i] { _ = r.bits(8) }
		}
		_ = r.ue()
		if r.ue() == 3 { _ = r.bits(1) }
		_ = r.ue()
		_ = r.ue()
		if r.bits(1) == 1 { for _ in 0..<4 { _ = r.ue() } }
		_ = r.ue()
		_ = r.ue()
		let pocBits = r.ue() + 4
		let ordering = r.bits(1) == 1
		for _ in (ordering ? 0 : subLayers)...subLayers { for _ in 0..<3 { _ = r.ue() } }
		for _ in 0..<6 { _ = r.ue() }
		if r.bits(1) == 1, r.bits(1) == 1 { // scaling lists
			for size in 0..<4 {
				for matrix in stride(from: 0, to: 6, by: size == 3 ? 3 : 1) {
					_ = matrix
					if r.bits(1) == 0 {
						_ = r.ue()
					} else {
						if size > 1 { _ = r.se() }
						for _ in 0..<min(64, 1 << (4 + size * 2)) { _ = r.se() }
					}
				}
			}
		}
		_ = r.bits(2) // amp, sao
		if r.bits(1) == 1 {
			_ = r.bits(8)
			_ = r.ue()
			_ = r.ue()
			_ = r.bits(1)
		}
		let sets = r.ue()
		guard sets <= 64 else { return nil }
		var deltas: [Int] = []
		for i in 0..<sets {
			var count = 0
			if i != 0, r.bits(1) == 1 {
				if i == sets { _ = r.ue() }
				_ = r.bits(1)
				_ = r.ue()
				let reference = deltas.last ?? 0
				for _ in 0...reference where r.bits(1) == 1 || r.bits(1) == 1 { count += 1 }
			} else {
				let negative = r.ue(), positive = r.ue()
				guard negative < 32, positive < 32 else { return nil }
				for _ in 0..<(negative + positive) {
					_ = r.ue()
					_ = r.bits(1)
				}
				count = negative + positive
			}
			deltas.append(count)
		}
		if r.bits(1) == 1 {
			let n = r.ue()
			guard n <= 32 else { return nil }
			for _ in 0..<n {
				_ = r.bits(pocBits)
				_ = r.bits(1)
			}
		}
		_ = r.bits(2)
		return r.bits(1) == 1 ? vui(&r) : nil
	}

	// MARK: MPEG-2 and MPEG-4 part 2

	/// Sequence header of MPEG-1/2 video.
	static func mpeg2(_ b: [UInt8]) -> VideoSize? {
		var i = 0
		while i + 8 < b.count {
			if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1, b[i + 3] == 0xB3 {
				let w = Int(b[i + 4]) << 4 | Int(b[i + 5] >> 4), h = Int(b[i + 5] & 15) << 8 | Int(b[i + 6])
				return w > 0 && h > 0 ? VideoSize(width: w, height: h, pixFmt: "yuv420p") : nil
			}
			i += 1
		}
		return nil
	}

	// MARK: Audio frames

	private static let acmodChannels = [2, 1, 2, 3, 3, 4, 4, 5]

	/// Channels of the first AC-3 or E-AC-3 syncframe.
	static func ac3Channels(_ b: [UInt8], enhanced: Bool) -> Int? {
		guard let i = findSync(b, [0x0B, 0x77]), i + 8 < b.count else { return nil }
		var r = BitReader(raw: Array(b[(i + 2)...].prefix(16)))
		if enhanced {
			_ = r.bits(16)
			let fscod = r.bits(2)
			_ = r.bits(fscod == 3 ? 2 : 2)
			let acmod = r.bits(3), lfe = r.bits(1)
			return acmodChannels[acmod] + lfe
		}
		_ = r.bits(16 + 8) // crc1, fscod + frmsizecod
		let bsid = r.bits(5)
		_ = r.bits(3)
		guard bsid <= 8 else { return nil }
		let acmod = r.bits(3)
		if acmod & 1 != 0, acmod != 1 { _ = r.bits(2) }
		if acmod & 4 != 0 { _ = r.bits(2) }
		if acmod == 2 { _ = r.bits(2) }
		return acmodChannels[acmod] + r.bits(1)
	}

	/// Channels of the first ADTS header.
	static func adtsChannels(_ b: [UInt8]) -> Int? {
		var i = 0
		while i + 7 < b.count {
			if b[i] == 0xFF, b[i + 1] & 0xF6 == 0xF0 {
				let cfg = Int(b[i + 2] & 1) << 2 | Int(b[i + 3] >> 6)
				return cfg == 0 ? nil : [0, 1, 2, 3, 4, 5, 6, 8][min(cfg, 7)]
			}
			i += 1
		}
		return nil
	}

	/// Layer ("mp1", "mp2", "mp3") and channels of the first MPEG audio frame whose successor is also a valid header.
	static func mpegAudio(_ b: [UInt8]) -> (codec: String, channels: Int)? {
		let rates = [44100, 48000, 32000]
		let kbps1 = [[0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448], [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
		             [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]]
		let kbps2 = [[0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256], [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
		             [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]]
		var i = 0
		while i + 4 < b.count {
			defer { i += 1 }
			guard b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0, b[i + 1] & 0x18 != 0x08, b[i + 1] & 0x06 != 0,
			      b[i + 2] >> 4 != 0xF, b[i + 2] >> 4 != 0, b[i + 2] >> 2 & 3 != 3 else { continue }
			let v = Int(b[i + 1] >> 3) & 3, layer = 4 - Int(b[i + 1] >> 1 & 3)
			let rate = rates[Int(b[i + 2] >> 2) & 3] / (v == 3 ? 1 : v == 2 ? 2 : 4)
			let kbps = (v == 3 ? kbps1 : kbps2)[layer - 1][Int(b[i + 2] >> 4)]
			let pad = Int(b[i + 2] >> 1) & 1
			let len = layer == 1 ? (12 * kbps * 1000 / rate + pad) * 4 : (layer == 3 && v != 3 ? 72 : 144) * kbps * 1000 / rate + pad
			guard len > 4, i + len + 2 < b.count, b[i + len] == 0xFF, b[i + len + 1] & 0xE0 == 0xE0 else { continue }
			return (["", "mp1", "mp2", "mp3"][layer], b[i + 3] >> 6 == 3 ? 1 : 2)
		}
		return nil
	}

	/// Bytes of the MPEG audio frame that starts with this 4-byte header.
	static func mpegFrameLength(_ h: [UInt8]) -> Int {
		let rates = [44100, 48000, 32000]
		let kbps1 = [[0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448], [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
		             [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]]
		let kbps2 = [[0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256], [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
		             [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]]
		guard h.count >= 4, h[1] & 0x06 != 0, h[2] >> 4 != 0xF, h[2] >> 4 != 0, h[2] >> 2 & 3 != 3 else { return 0 }
		let v = Int(h[1] >> 3) & 3, layer = 4 - Int(h[1] >> 1 & 3)
		let rate = rates[Int(h[2] >> 2) & 3] / (v == 3 ? 1 : v == 2 ? 2 : 4)
		let kbps = (v == 3 ? kbps1 : kbps2)[layer - 1][Int(h[2] >> 4)]
		let pad = Int(h[2] >> 1) & 1
		return layer == 1 ? (12 * kbps * 1000 / rate + pad) * 4 : (layer == 3 && v != 3 ? 72 : 144) * kbps * 1000 / rate + pad
	}

	private static let dtsChannels = [1, 2, 2, 2, 2, 3, 3, 4, 4, 5, 6, 6, 6, 7, 8, 8]

	/// Channels of the first DTS core frame.
	static func dtsChannels(_ b: [UInt8]) -> Int? {
		guard let i = findSync(b, [0x7F, 0xFE, 0x80, 0x01]), i + 16 < b.count else { return nil }
		var r = BitReader(raw: Array(b[(i + 4)...].prefix(12)))
		_ = r.bits(1 + 5 + 1 + 7 + 14)
		let amode = r.bits(6)
		_ = r.bits(4 + 5 + 1 + 1 + 1 + 1 + 1 + 3 + 1 + 1)
		let lfe = r.bits(2)
		guard amode < dtsChannels.count else { return nil }
		return dtsChannels[amode] + (lfe > 0 ? 1 : 0)
	}

	private static func findSync(_ b: [UInt8], _ pattern: [UInt8]) -> Int? {
		guard b.count >= pattern.count else { return nil }
		for i in 0...(b.count - pattern.count) where b[i] == pattern[0] && Array(b[i..<i + pattern.count]) == pattern { return i }
		return nil
	}
}

nonisolated extension BitReader {
	/// Signed Exp-Golomb.
	mutating func se() -> Int {
		let k = ue()
		return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
	}
}
