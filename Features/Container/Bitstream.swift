import Foundation

/// Conversions of codec data between the forms containers and transport streams use.
nonisolated enum Bitstream {
	private static let startCode: [UInt8] = [0, 0, 0, 1]

	/// Prepares video packets for MPEG-TS: length-prefixed NAL units become Annex B, an access unit delimiter
	/// leads every packet and keyframes carry the parameter sets.
	struct AnnexB {
		private let hevc: Bool
		private let lengthSize: Int
		private let parameterSets: [UInt8]

		/// nil for codecs that need no conversion or a malformed configuration.
		init?(codec: String, config: [UInt8]) {
			if codec == "h264", let c = Bitstream.avcConfig(config) {
				(hevc, lengthSize, parameterSets) = (false, c.lengthSize, c.sets)
			} else if codec == "hevc", let c = Bitstream.hvcConfig(config) {
				(hevc, lengthSize, parameterSets) = (true, c.lengthSize, c.sets)
			} else {
				return nil
			}
		}

		func convert(_ data: [UInt8], keyframe: Bool) -> [UInt8]? {
			var out: [UInt8] = []
			out.reserveCapacity(data.count + 64)
			var units: [Range<Int>] = []
			var p = 0
			while p + lengthSize <= data.count {
				var n = 0
				for i in 0..<lengthSize { n = n << 8 | Int(data[p + i]) }
				p += lengthSize
				guard n > 0, p + n <= data.count else { return nil }
				units.append(p..<p + n)
				p += n
			}
			guard p == data.count, !units.isEmpty else { return nil }
			func type(_ r: Range<Int>) -> Int { hevc ? Int(data[r.lowerBound] >> 1) & 0x3F : Int(data[r.lowerBound]) & 0x1F }
			let hasAUD = type(units[0]) == (hevc ? 35 : 9)
			if !hasAUD { out += startCode + (hevc ? [0x46, 0x01, 0x50] : [0x09, 0xF0]) }
			let hasSets = units.contains { hevc ? (32...34).contains(type($0)) : (7...8).contains(type($0)) }
			if keyframe, !hasSets { out += parameterSets }
			for u in units {
				out += startCode
				out += data[u]
			}
			return out
		}
	}

	/// Length size and the SPS and PPS of an avcC record, as Annex B.
	static func avcConfig(_ b: [UInt8]) -> (lengthSize: Int, sets: [UInt8])? {
		guard b.count > 7, b[0] == 1 else { return nil }
		var c = Cursor(b, from: 5)
		var sets: [UInt8] = []
		do {
			for _ in 0..<(try c.u8() & 0x1F) {
				let n = try c.u16()
				sets += startCode + (try c.take(n))
			}
			for _ in 0..<(try c.u8()) {
				let n = try c.u16()
				sets += startCode + (try c.take(n))
			}
		} catch { return nil }
		return (Int(b[4] & 3) + 1, sets)
	}

	/// Length size and the parameter sets of an hvcC record, as Annex B.
	static func hvcConfig(_ b: [UInt8]) -> (lengthSize: Int, sets: [UInt8])? {
		guard b.count > 23, b[0] == 1 else { return nil }
		var c = Cursor(b, from: 22)
		var sets: [UInt8] = []
		do {
			for _ in 0..<(try c.u8()) {
				_ = try c.u8()
				for _ in 0..<(try c.u16()) {
					let n = try c.u16()
					sets += startCode + (try c.take(n))
				}
			}
		} catch { return nil }
		return (Int(b[21] & 3) + 1, sets)
	}

	/// ADTS headers for raw AAC frames, from the AudioSpecificConfig.
	struct ADTS {
		private let profile: Int
		private let rate: Int
		private let channels: Int

		init?(config: [UInt8]) {
			var r = BitReader(raw: config)
			var type = r.bits(5)
			if type == 31 { type = 32 + r.bits(6) }
			let idx = r.bits(4)
			guard idx < 13 else { return nil }
			let cfg = r.bits(4)
			if type == 5 || type == 29 {
				// HE-AAC: the core codec follows the extension rate.
				if r.bits(4) == 15 { _ = r.bits(24) }
				type = r.bits(5)
			}
			guard (1...4).contains(type), cfg > 0, cfg < 8 else { return nil }
			(profile, rate, channels) = (type - 1, idx, cfg)
		}

		func wrap(_ frame: [UInt8]) -> [UInt8] {
			let n = frame.count + 7
			let header: [Int] = [0xFF, 0xF1, profile << 6 | rate << 2 | channels >> 2, (channels & 3) << 6 | n >> 11,
			                     n >> 3 & 0xFF, (n & 7) << 5 | 0x1F, 0xFC]
			return header.map { UInt8($0) } + frame
		}
	}
}
