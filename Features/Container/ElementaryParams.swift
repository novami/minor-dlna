import Foundation

/// Size, pixel format, colours and channel layout read from the first bytes of an elementary stream or from the
/// parameter sets of a configuration record, for what the containers do not state.
nonisolated enum ElementaryParams {
	/// The first NAL unit of a type in an Annex B stream (header bytes included), at most `limit` bytes of it.
	static func nalUnit(_ b: [UInt8], hevc: Bool, type: Int, limit: Int = 2048) -> [UInt8]? {
		Bitstream.annexBUnits(b).first { Bitstream.nalType(b[$0.lowerBound], hevc: hevc) == type }.map { Array(b[$0].prefix(limit)) }
	}

	struct VideoSize {
		var width: Int
		var height: Int
		var pixFmt: String
	}

	/// What a sequence parameter set says; parts that make no sense or are not stated are nil.
	struct SequenceParams {
		var size: VideoSize?
		var colour: MediaTrack.Colour?
	}

	private static func size(_ w: Int, _ h: Int, chroma: Int, depth: Int) -> VideoSize? {
		guard w > 0, h > 0, w < 20000, h < 20000, chroma <= 3 else { return nil }
		return VideoSize(width: w, height: h, pixFmt: VideoParams.pixFmt(chroma: chroma, depth: min(depth, 16)))
	}

	// MARK: H.264

	static func h264(sps nal: [UInt8]) -> SequenceParams? {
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
		return SequenceParams(size: size(wMbs * 16 - (crop.0 + crop.1) * unitX, hMaps * 16 * (2 - frameMbsOnly) - (crop.2 + crop.3) * unitY,
		                                 chroma: chroma, depth: depth), colour: vui(&r))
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

	static func hevc(sps nal: [UInt8]) -> SequenceParams? {
		guard nal.count > 8 else { return nil }
		var r = BitReader(nal: Array(nal.dropFirst(2)))
		_ = r.bits(4)
		let subLayers = r.bits(3)
		_ = r.bits(1)
		_ = r.bits(96) // general profile, tier, level
		r.skipSubLayers(subLayers)
		_ = r.ue()
		let chroma = r.ue()
		if chroma == 3 { _ = r.bits(1) }
		var w = r.ue(), h = r.ue()
		if r.bits(1) == 1 {
			let sx = chroma == 1 || chroma == 2 ? 2 : 1, sy = chroma == 1 ? 2 : 1
			w -= (r.ue() + r.ue()) * sx
			h -= (r.ue() + r.ue()) * sy
		}
		let depth = r.ue() + 8
		return SequenceParams(size: size(w, h, chroma: chroma, depth: depth), colour: hevcColour(&r, subLayers: subLayers))
	}

	/// Goes on after the luma bit depth of the sequence parameter set, up to the video usability information.
	private static func hevcColour(_ r: inout BitReader, subLayers: Int) -> MediaTrack.Colour? {
		_ = r.ue()
		let pocBits = r.ue() + 4
		guard pocBits <= 16 else { return nil }
		let ordering = r.bits(1) == 1
		for _ in (ordering ? 0 : subLayers)...subLayers { for _ in 0..<3 { _ = r.ue() } }
		for _ in 0..<6 { _ = r.ue() }
		if r.bits(1) == 1, r.bits(1) == 1 { // scaling lists
			for size in 0..<4 {
				for _ in 0..<(size == 3 ? 2 : 6) {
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
		/// Pictures in the previous reference picture set.
		var count = 0
		for i in 0..<sets {
			if i != 0, r.bits(1) == 1 {
				_ = r.bits(1)
				_ = r.ue()
				var used = 0
				for _ in 0...count where r.bits(1) == 1 || r.bits(1) == 1 { used += 1 }
				count = used
			} else {
				let negative = r.ue(), positive = r.ue()
				guard negative < 32, positive < 32 else { return nil }
				count = negative + positive
				for _ in 0..<count {
					_ = r.ue()
					_ = r.bits(1)
				}
			}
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
		return vui(&r)
	}

	// MARK: Colour description (VUI)

	/// The colour description in the video usability information of an H.264 or HEVC stream, from the parameter
	/// sets of its configuration record.
	static func colour(codec: String, config: [UInt8]) -> MediaTrack.Colour? {
		if codec == "h264" { return avcSPS(config).flatMap { h264(sps: $0)?.colour } }
		if codec == "hevc", config.count > 23, config[0] == 1 {
			var c = Cursor(config, from: 22)
			guard let arrays = try? c.u8() else { return nil }
			for _ in 0..<arrays {
				guard let type = try? c.u8(), let count = try? c.u16() else { return nil }
				for _ in 0..<count {
					guard let n = try? c.u16(), let nal = try? c.take(n) else { return nil }
					if type & 0x3F == 33 { return hevc(sps: nal)?.colour }
				}
			}
		}
		return nil
	}

	/// The first sequence parameter set of an avcC record.
	static func avcSPS(_ b: [UInt8]) -> [UInt8]? {
		guard b.count > 8, b[0] == 1, b[5] & 0x1F >= 1 else { return nil }
		let n = Int(b[6]) << 8 | Int(b[7])
		return n > 1 && 8 + n <= b.count ? Array(b[8..<8 + n]) : nil
	}

	private static func vui(_ r: inout BitReader) -> MediaTrack.Colour? {
		guard r.bits(1) == 1 else { return nil }
		if r.bits(1) == 1, r.bits(8) == 255 { _ = r.bits(32) } // aspect ratio
		if r.bits(1) == 1 { _ = r.bits(1) } // overscan
		guard r.bits(1) == 1 else { return nil }
		_ = r.bits(3)
		let full = r.bits(1) == 1
		guard r.bits(1) == 1 else { return nil }
		return MediaTrack.Colour(primaries: r.bits(8), transfer: r.bits(8), matrix: r.bits(8), fullRange: full)
	}

	// MARK: MPEG-1 and MPEG-2

	/// Sequence header of MPEG-1/2 video.
	static func mpeg2(_ b: [UInt8]) -> VideoSize? {
		var i = 0
		while i + 8 < b.count {
			if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1, b[i + 3] == 0xB3 {
				let w = Int(b[i + 4]) << 4 | Int(b[i + 5] >> 4), h = Int(b[i + 5] & 15) << 8 | Int(b[i + 6])
				return size(w, h, chroma: 1, depth: 8)
			}
			i += 1
		}
		return nil
	}

	// MARK: Audio frames

	private static let acmodChannels = [2, 1, 2, 3, 3, 4, 4, 5]

	/// Channels of an AC-3 or E-AC-3 stream from its coding mode (3 bits) and the bit for the LFE channel.
	static func ac3Channels(acmod: Int, lfe: Int) -> Int { acmodChannels[acmod & 7] + lfe }

	/// Channels of the first AC-3 or E-AC-3 syncframe.
	static func ac3Channels(_ b: [UInt8], enhanced: Bool) -> Int? {
		guard let i = findSync(b, [0x0B, 0x77]), i + 8 < b.count else { return nil }
		var r = BitReader(raw: Array(b[(i + 2)...].prefix(16)))
		if enhanced {
			_ = r.bits(16 + 4) // type, size and rates
			return ac3Channels(acmod: r.bits(3), lfe: r.bits(1))
		}
		_ = r.bits(16 + 8) // crc1, fscod + frmsizecod
		let bsid = r.bits(5)
		_ = r.bits(3)
		guard bsid <= 8 else { return nil }
		let acmod = r.bits(3)
		if acmod & 1 != 0, acmod != 1 { _ = r.bits(2) }
		if acmod & 4 != 0 { _ = r.bits(2) }
		if acmod == 2 { _ = r.bits(2) }
		return ac3Channels(acmod: acmod, lfe: r.bits(1))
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
		for i in 0...(b.count - pattern.count) where b[i] == pattern[0] && b[i..<i + pattern.count].elementsEqual(pattern) { return i }
		return nil
	}
}

nonisolated extension BitReader {
	/// Signed Exp-Golomb.
	mutating func se() -> Int {
		let k = ue()
		return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
	}

	/// The profiles and levels of the sub-layers, which follow the general ones in an HEVC parameter set.
	mutating func skipSubLayers(_ n: Int) {
		guard n > 0 else { return }
		let present = (0..<n).map { _ in (profile: bits(1) == 1, level: bits(1) == 1) }
		_ = bits(2 * (8 - n))
		for p in present { _ = bits((p.profile ? 88 : 0) + (p.level ? 8 : 0)) }
	}
}
