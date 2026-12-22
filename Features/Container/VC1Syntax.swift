import Foundation

/// The small code tables of the picture and macroblock layers (sections 7.1.3 and 7.1.4 of SMPTE ST 421).
nonisolated enum VC1Syntax {
	/// A damaged stream must not give a quantizer outside 1 to 31, a zero divides by zero.
	static func quantizer(_ q: Int) -> Int { min(max(q, 1), 31) }

	/// A transform type decoded from TTMB or TTBLK: size 0 8x8, 1 8x4, 2 4x8, 3 4x4, pattern bit 0 the first and bit 1 the second sub block.
	struct TransformChoice {
		var type: Int
		var perMacroblock: Bool
		var pattern: Int
	}

	private static func table(_ rows: [(String, Int)]) -> (VC1VLC, [Int]) {
		var codes: [UInt32] = []
		var sizes: [UInt8] = []
		var values: [Int] = []
		for (bits, value) in rows {
			codes.append(UInt32(bits, radix: 2) ?? 0)
			sizes.append(UInt8(bits.count))
			values.append(value)
		}
		return (VC1VLC(VC1Tables.Code(codes: codes, sizes: sizes), symbols: Array(0..<rows.count)), values)
	}

	/// Encodes a transform choice as `type | macroblock << 2 | pattern << 3`.
	private static func choice(_ type: Int, _ macroblock: Bool, _ pattern: Int) -> Int { type | (macroblock ? 4 : 0) | pattern << 3 }

	private static let macroblockTables: [(VC1VLC, [Int])] = [
		table([("11", choice(0, false, 0)), ("101110", choice(1, false, 2)), ("1011111", choice(1, false, 1)), ("00", choice(1, false, 3)),
			("10110", choice(2, false, 2)), ("10101", choice(2, false, 1)), ("01", choice(2, false, 3)), ("100", choice(3, false, 0)),
			("10100", choice(0, true, 0)), ("1011110001", choice(1, true, 2)), ("101111001", choice(1, true, 1)),
			("101111011", choice(1, true, 3)), ("101111000000", choice(2, true, 2)), ("101111000001", choice(2, true, 1)),
			("10111100001", choice(2, true, 3)), ("101111010", choice(3, true, 0))]),
		table([("110", choice(0, false, 0)), ("0110", choice(1, false, 2)), ("0011", choice(1, false, 1)), ("0111", choice(1, false, 3)),
			("1111", choice(2, false, 2)), ("1110", choice(2, false, 1)), ("000", choice(2, false, 3)), ("010", choice(3, false, 0)),
			("10", choice(0, true, 0)), ("0010100", choice(1, true, 2)), ("0010001", choice(1, true, 1)), ("001011", choice(1, true, 3)),
			("001001", choice(2, true, 2)), ("00100001", choice(2, true, 1)), ("0010101", choice(2, true, 3)),
			("00100000", choice(3, true, 0))]),
		table([("110", choice(0, false, 0)), ("000", choice(1, false, 2)), ("1110", choice(1, false, 1)), ("00101", choice(1, false, 3)),
			("010", choice(2, false, 2)), ("011", choice(2, false, 1)), ("0011", choice(2, false, 3)), ("1111", choice(3, false, 0)),
			("10", choice(0, true, 0)), ("0010000001", choice(1, true, 2)), ("00100001", choice(1, true, 1)),
			("001001", choice(1, true, 3)), ("00100000001", choice(2, true, 2)), ("001000001", choice(2, true, 1)),
			("0010001", choice(2, true, 3)), ("00100000000", choice(3, true, 0))])
	]

	private static let blockTables: [(VC1VLC, [Int])] = [
		table([("00", choice(1, false, 3)), ("01", choice(2, false, 3)), ("11", choice(0, false, 0)), ("101", choice(3, false, 0)),
			("10000", choice(1, false, 1)), ("10001", choice(1, false, 2)), ("10010", choice(2, false, 2)), ("10011", choice(2, false, 1))]),
		table([("11", choice(0, false, 0)), ("000", choice(2, false, 2)), ("001", choice(2, false, 1)), ("010", choice(3, false, 0)),
			("011", choice(1, false, 3)), ("101", choice(2, false, 3)), ("1000", choice(1, false, 2)), ("1001", choice(1, false, 1))]),
		table([("01", choice(0, false, 0)), ("000", choice(2, false, 3)), ("001", choice(3, false, 0)), ("100", choice(1, false, 2)),
			("110", choice(2, false, 2)), ("111", choice(2, false, 1)), ("1010", choice(1, false, 3)), ("1011", choice(1, false, 1))])
	]

	private static let fourByFourTables: [(VC1VLC, [Int])] = [
		table([("1", 15), ("0000", 11), ("0001", 13), ("0010", 7), ("00110", 12), ("00111", 3), ("01000", 10), ("01001", 5),
			("01010", 8), ("01011", 4), ("01100", 2), ("01110", 1), ("01111", 14), ("011010", 6), ("011011", 9)]),
		table([("01", 15), ("000", 2), ("0011", 12), ("1000", 3), ("1001", 10), ("1010", 5), ("1101", 8), ("1110", 1), ("1111", 4),
			("00100", 6), ("00101", 9), ("10110", 14), ("10111", 7), ("11000", 13), ("11001", 11)]),
		table([("010", 4), ("011", 8), ("101", 1), ("110", 2), ("0001", 12), ("0010", 3), ("0011", 10), ("1000", 5), ("1111", 15),
			("00000", 6), ("00001", 9), ("10010", 14), ("10011", 13), ("11100", 7), ("11101", 11)])
	]

	private static func rateIndex(_ pquant: Int) -> Int { pquant <= 4 ? 0 : (pquant <= 12 ? 1 : 2) }

	private static func unpack(_ v: Int) -> TransformChoice { TransformChoice(type: v & 3, perMacroblock: v & 4 != 0, pattern: v >> 3) }

	static func macroblockTransform(_ bits: inout PictureBits, pquant: Int) -> TransformChoice? {
		let (vlc, values) = macroblockTables[rateIndex(pquant)]
		return vlc.read(&bits).map { unpack(values[$0]) }
	}

	static func blockTransform(_ bits: inout PictureBits, pquant: Int) -> TransformChoice? {
		let (vlc, values) = blockTables[rateIndex(pquant)]
		return vlc.read(&bits).map { unpack(values[$0]) }
	}

	/// The 4 bit sub block pattern of a 4x4 transform.
	static func fourByFourPattern(_ bits: inout PictureBits, pquant: Int) -> Int? {
		let (vlc, values) = fourByFourTables[rateIndex(pquant)]
		return vlc.read(&bits).map { values[$0] }
	}

	/// The sub block pattern of an 8x4 or 4x8 transform: 0 -> both, 10 -> second (bottom or right), 11 -> first (top or left).
	static func halfPattern(_ bits: inout PictureBits) -> Int {
		if bits.read(1) == 0 { return 3 }
		return bits.read(1) == 0 ? 2 : 1
	}

	/// MVMODE (second false) or MVMODE2 (second true, after intensity compensation); `intensity` means that MVMODE2 and the scale follow.
	static func mvMode(_ bits: inout PictureBits, pquant: Int, second: Bool) -> (mode: VC1MotionMode, intensity: Bool) {
		if pquant > 12 {
			if bits.read(1) == 1 { return (.halfPelBilinear, false) }
			if bits.read(1) == 1 { return (.quarter, false) }
			if bits.read(1) == 1 { return (.halfPel, false) }
			if second || bits.read(1) == 0 { return (.mixed, false) }
			return (.quarter, true)
		}
		if bits.read(1) == 1 { return (.quarter, false) }
		if bits.read(1) == 1 { return (.mixed, false) }
		if bits.read(1) == 1 { return (.halfPel, false) }
		if second || bits.read(1) == 0 { return (.halfPelBilinear, false) }
		return (.quarter, true)
	}

	/// BFRACTION: numerator and denominator, or nil for the BI marker.
	static func fraction(_ bits: inout PictureBits) -> (Int, Int)? {
		let short: [(Int, Int)] = [(1, 2), (1, 3), (2, 3), (1, 4), (3, 4), (1, 5), (2, 5)]
		let first = bits.read(3)
		if first < 7 { return short[first] }
		let long: [(Int, Int)] = [(3, 5), (4, 5), (1, 6), (5, 6), (1, 7), (2, 7), (3, 7), (4, 7), (5, 7), (6, 7), (1, 8), (3, 8), (5, 8), (7, 8)]
		let rest = bits.read(4)
		return rest < long.count ? long[rest] : (rest == 14 ? (1, 2) : nil)
	}
}
