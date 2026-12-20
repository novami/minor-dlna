import Foundation

nonisolated extension MPEG4Decoder {
	// MARK: Scale factors

	static func dcScaler(luma: Bool, quant q: Int) -> Int {
		if luma { return q < 5 ? 8 : q < 9 ? 2 * q : q < 25 ? q + 8 : 2 * q - 16 }
		return q < 5 ? 8 : q < 25 ? (q + 13) / 2 : q - 6
	}

	/// Coefficients of a block as levels in raster order, from the variable length codes; `start` is 1 when the DC was sent apart.
	func readCoefficients(intra: Bool, start: Int, scan: [Int], into levels: inout [Int32]) throws {
		let limits = intra ? Self.tcoefIntra : Self.tcoefInter
		var i = start
		while true {
			guard let row = limits.vlc.read(&bits) else { throw Failure.invalid }
			var last = 0, run = 0, level = 0
			if row == -1 {
				let escapeType = bits.flag() ? (bits.flag() ? 3 : 2) : 1
				if escapeType == 1 { // level is increased by the largest level of the run
					guard let r = limits.vlc.read(&bits), r >= 0 else { throw Failure.invalid }
					last = limits.vlc.value(r, 2)
					run = limits.vlc.value(r, 3)
					level = limits.vlc.value(r, 4) + limits.maxLevel[last][run]
					if bits.flag() { level = -level }
				} else if escapeType == 2 { // run is increased by the largest run of the level
					guard let r = limits.vlc.read(&bits), r >= 0 else { throw Failure.invalid }
					last = limits.vlc.value(r, 2)
					level = limits.vlc.value(r, 4)
					run = limits.vlc.value(r, 3) + limits.maxRun[last][level] + 1
					if bits.flag() { level = -level }
				} else { // fixed length
					last = bits.read(1)
					run = bits.read(6)
					_ = bits.read(1)
					level = bits.read(12)
					if level >= 2048 { level -= 4096 }
					_ = bits.read(1)
				}
			} else {
				last = limits.vlc.value(row, 2)
				run = limits.vlc.value(row, 3)
				level = limits.vlc.value(row, 4)
				if bits.flag() { level = -level }
			}
			i += run
			guard i < 64, level != 0 else { throw Failure.invalid }
			levels[scan[i]] = Int32(level)
			i += 1
			if last == 1 { break }
			if bits.overrun { throw Failure.invalid }
		}
	}

	/// Dequantised coefficients, in place; the DC of an intra block is not touched.
	func dequantize(_ c: inout [Int32], intra: Bool, quant q: Int) {
		let first = intra ? 1 : 0
		if layer.quantType == 0 {
			let qmul = Int32(2 * q), qadd = Int32((q - 1) | 1)
			for i in first..<64 where c[i] != 0 {
				let v = c[i] > 0 ? c[i] * qmul + qadd : c[i] * qmul - qadd
				c[i] = min(max(v, -2048), 2047)
			}
			return
		}
		let matrix = intra ? layer.intraMatrix : layer.interMatrix
		var sum: Int32 = intra ? c[0] : 0
		for i in first..<64 where c[i] != 0 {
			let l = Int(c[i]), m = matrix[i]
			var v: Int
			if intra {
				v = (abs(l) * q * m) >> 3
			} else {
				v = ((2 * abs(l) + 1) * q * m) >> 4
			}
			if l < 0 { v = -v }
			let clipped = Int32(min(max(v, -2048), 2047))
			c[i] = clipped
			sum += clipped
		}
		if sum & 1 == 0 { c[63] = c[63] & 1 == 0 ? c[63] + 1 : c[63] - 1 }
	}
}
