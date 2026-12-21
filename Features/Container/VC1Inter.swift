import Foundation

/// A motion vector candidate for prediction (section 8.3.5.3).
nonisolated struct VC1Candidate {
	var x = 0
	var y = 0
	var inside = false
	var intra = false
}

nonisolated struct VC1MotionData {
	var more = false
	var intra = false
	var dx = 0
	var dy = 0
}

nonisolated extension VC1Decoder {
	private static let sizeTable = [0, 2, 3, 4, 5, 8]
	private static let offsetTable = [0, 1, 3, 7, 15, 31]
	private static let longBits = [(9, 8), (10, 9), (12, 10), (13, 11)]

	/// MVDATA or BLKMVDATA: the differential in quarter samples, whether the block is intra and whether coefficients follow.
	func readMotionData() throws -> VC1MotionData {
		guard var index = Self.mvCodes[header.mvTable].read(&bits) else { throw VC1Error.corrupt }
		index += 1
		var data = VC1MotionData()
		if index >= 37 {
			data.more = true
			index -= 37
		}
		let halfPel = header.motion == .halfPel || header.motion == .halfPelBilinear
		let hp = halfPel ? 1 : 0
		if index == 35 {
			let (kx, ky) = Self.longBits[header.mvRange]
			data.dx = bits.read(kx - hp)
			data.dy = bits.read(ky - hp)
		} else if index == 36 {
			data.intra = true
		} else if index > 0 {
			func component(_ i: Int) -> Int {
				let size = Self.sizeTable[i] - (halfPel && i == 5 ? 1 : 0)
				let val = bits.read(size)
				let sign = -(val & 1)
				return (sign ^ ((val >> 1) + Self.offsetTable[i])) - sign
			}
			data.dx = component(index % 6)
			data.dy = component(index / 6)
		}
		if halfPel {
			data.dx *= 2
			data.dy *= 2
		}
		return data
	}

	private func candidate(_ bx: Int, _ by: Int) -> VC1Candidate {
		guard bx >= 0, by >= 0, bx < lumaW, by < mbH * 2 else { return VC1Candidate() }
		let i = by * lumaW + bx
		if current.intra[i] { return VC1Candidate(x: 0, y: 0, inside: true, intra: true) }
		return VC1Candidate(x: Int(current.motionX[i]), y: Int(current.motionY[i]), inside: true, intra: false)
	}

	private func median(_ a: Int, _ b: Int, _ c: Int) -> Int { max(min(a, b), min(max(a, b), c)) }

	/// The motion vector predictor of the luma block at block position (bx, by), reading HYBRIDPRED when it is present.
	/// `whole` is true for a 1-MV macroblock where the predictors come from the neighbouring macroblocks.
	func predictedVector(bx: Int, by: Int, whole: Bool) -> (Int, Int) {
		let lastColumn = (bx / 2) == mbW - 1
		let a = candidate(bx, by - 1)
		let c = candidate(bx - 1, by)
		let b: VC1Candidate
		if whole {
			b = lastColumn ? candidate(bx - 1, by - 1) : candidate(bx + 2, by - 1)
		} else if bx & 1 == 1 && by & 1 == 0 {
			b = lastColumn ? candidate(bx - 1, by - 1) : candidate(bx + 1, by - 1)
		} else if (bx == 0 && by & 1 == 0) || (bx & 1 == 0 && by & 1 == 1) {
			b = candidate(bx + 1, by - 1)
		} else {
			b = candidate(bx - 1, by - 1)
		}
		var px = 0, py = 0
		if a.inside {
			if !c.inside && !b.inside {
				px = a.x
				py = a.y
			} else {
				px = median(a.x, b.x, c.x)
				py = median(a.y, b.y, c.y)
			}
		} else if c.inside {
			px = c.x
			py = c.y
		}
		// Pull the predictor back so that the block it points to touches the picture.
		let limit = whole ? -60 : -28
		let qx = bx * 8 * 4, qy = by * 8 * 4
		let maxX = mbW * 16 * 4 - 4, maxY = mbH * 16 * 4 - 4
		if qx + px < limit { px = limit - qx }
		if qx + px > maxX { px = maxX - qx }
		if qy + py < limit { py = limit - qy }
		if qy + py > maxY { py = maxY - qy }
		guard a.inside, c.inside else { return (px, py) }
		let distanceA = a.intra ? abs(px) + abs(py) : abs(px - a.x) + abs(py - a.y)
		let distanceC = c.intra ? abs(px) + abs(py) : abs(px - c.x) + abs(py - c.y)
		if distanceA > 32 || distanceC > 32 { return bits.flag() ? (a.x, a.y) : (c.x, c.y) }
		return (px, py)
	}

	/// The vector from the predictor and the differential, wrapped into the range of the picture.
	func wrapVector(_ p: (Int, Int), _ d: VC1MotionData) -> (Int, Int) {
		let rx = [256, 512, 2048, 4096][header.mvRange]
		let ry = [128, 256, 512, 1024][header.mvRange]
		return (((p.0 + d.dx + rx) & (2 * rx - 1)) - rx, ((p.1 + d.dy + ry) & (2 * ry - 1)) - ry)
	}

	func storeVector(bx: Int, by: Int, _ v: (Int, Int)) {
		let i = by * lumaW + bx
		current.motionX[i] = Int16(truncatingIfNeeded: v.0)
		current.motionY[i] = Int16(truncatingIfNeeded: v.1)
		current.intra[i] = false
		blockIntra[i] = false
	}

	func storeIntraBlockMark(bx: Int, by: Int) {
		let i = by * lumaW + bx
		current.motionX[i] = 0
		current.motionY[i] = 0
		current.intra[i] = true
		blockIntra[i] = true
	}
}
