import Foundation

/// Reads bits and Exp-Golomb numbers from a video parameter set; reading past the end yields zeros.
nonisolated struct BitReader {
	private let bytes: [UInt8]
	private var bit = 0

	/// Removes the emulation prevention bytes (00 00 03) of a NAL unit payload.
	init(nal: [UInt8]) {
		var out: [UInt8] = []
		out.reserveCapacity(nal.count)
		var zeros = 0
		for b in nal {
			if zeros >= 2, b == 3 {
				zeros = 0
				continue
			}
			zeros = b == 0 ? zeros + 1 : 0
			out.append(b)
		}
		bytes = out
	}

	init(raw: [UInt8]) { bytes = raw }

	mutating func bits(_ n: Int) -> Int {
		var v = 0
		for _ in 0..<n {
			let i = bit >> 3
			let b = i < bytes.count ? Int(bytes[i] >> (7 - UInt8(bit & 7))) & 1 : 0
			v = v << 1 | b
			bit += 1
		}
		return v
	}

	mutating func ue() -> Int {
		var zeros = 0
		while bits(1) == 0, zeros < 32, bit < bytes.count * 8 { zeros += 1 }
		return (1 << zeros) - 1 + bits(zeros)
	}
}

/// Pixel format names from codec configuration, in ffprobe's spelling.
nonisolated enum VideoParams {
	static func pixFmt(chroma: Int, depth: Int) -> String {
		let base = chroma == 0 ? "gray" : chroma == 1 ? "yuv420p" : chroma == 2 ? "yuv422p" : "yuv444p"
		return depth > 8 ? base + String(depth) + "le" : base
	}

	/// From the SPS of an H.264 stream (without the NAL header byte).
	static func h264(sps: [UInt8]) -> String {
		guard sps.count > 3 else { return "yuv420p" }
		var r = BitReader(nal: Array(sps.dropFirst()))
		let profile = r.bits(8)
		_ = r.bits(16) // constraint flags, level
		_ = r.ue()
		guard [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) else { return "yuv420p" }
		let chroma = r.ue()
		if chroma == 3 { _ = r.bits(1) }
		let depth = r.ue() + 8
		return pixFmt(chroma: min(chroma, 3), depth: min(max(depth, 8), 14))
	}

	/// From an avcC record.
	static func avcC(_ b: [UInt8]) -> String? {
		guard b.count > 8, b[0] == 1, b[5] & 0x1F >= 1 else { return nil }
		let len = Int(b[6]) << 8 | Int(b[7])
		guard 8 + len <= b.count, len > 1 else { return nil }
		return h264(sps: Array(b[8..<8 + len]))
	}

	/// From an hvcC record.
	static func hvcC(_ b: [UInt8]) -> String? {
		guard b.count > 18 else { return nil }
		return pixFmt(chroma: Int(b[16] & 3), depth: Int(b[17] & 7) + 8)
	}

	/// From the AV1CodecConfigurationRecord.
	static func av1C(_ b: [UInt8]) -> String? {
		guard b.count >= 4, b[0] & 0x80 != 0 else { return nil }
		let high = b[2] & 0x40 != 0, twelve = b[2] & 0x20 != 0, mono = b[2] & 0x10 != 0
		let sx = b[2] & 0x08 != 0, sy = b[2] & 0x04 != 0
		let depth = twelve ? 12 : high ? 10 : 8
		return pixFmt(chroma: mono ? 0 : sx && sy ? 1 : sx ? 2 : 3, depth: depth)
	}

	/// From the Matroska CodecPrivate of VP9: (id, length, value) features.
	static func vp9(_ b: [UInt8]) -> String? {
		var chroma = 1, depth = 8
		var p = 0
		while p + 2 <= b.count {
			let id = b[p], len = Int(b[p + 1])
			guard len >= 1, p + 2 + len <= b.count else { break }
			if id == 3 { depth = Int(b[p + 2]) }
			if id == 4 { chroma = b[p + 2] == 3 ? 3 : b[p + 2] == 2 ? 2 : 1 }
			p += 2 + len
		}
		return pixFmt(chroma: chroma, depth: depth)
	}

	/// From the first frame of a VP9 stream, when the container carries no configuration.
	static func vp9(frame b: [UInt8]) -> String? {
		var r = BitReader(raw: b)
		guard r.bits(2) == 2 else { return nil }
		let low = r.bits(1), high = r.bits(1)
		let profile = high << 1 | low
		if profile == 3 { _ = r.bits(1) }
		if r.bits(1) == 1 { return nil } // show_existing_frame
		guard r.bits(1) == 0 else { return nil } // not a key frame
		_ = r.bits(2) // show_frame, error_resilient_mode
		guard r.bits(24) == 0x498342 else { return nil }
		let depth = profile >= 2 ? (r.bits(1) == 1 ? 12 : 10) : 8
		let space = r.bits(3)
		if space != 7 {
			_ = r.bits(1)
			if profile == 1 || profile == 3 {
				let sx = r.bits(1), sy = r.bits(1)
				return pixFmt(chroma: sx == 1 && sy == 1 ? 1 : sx == 1 ? 2 : 3, depth: depth)
			}
			return pixFmt(chroma: 1, depth: depth)
		}
		return pixFmt(chroma: 3, depth: depth)
	}
}
