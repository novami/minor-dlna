import Foundation

/// Sample interpolation of the motion compensation of SMPTE ST 421 (8.3.6.5): bicubic and bilinear filters.
/// A reference plane: its samples, the row stride and the last sample position beyond which the edge samples repeat.
nonisolated struct VC1Reference {
	let base: UnsafePointer<UInt8>
	let stride: Int
	let limitX: Int
	let limitY: Int
	/// The lines of the two fields repeat separately beyond the top and bottom edge (8.3.2).
	var fieldEdges = false

	func line(_ y: Int) -> Int {
		if y < 0 { return fieldEdges ? y & 1 : 0 }
		if y > limitY { return fieldEdges ? limitY - ((y - limitY) & 1) : limitY }
		return y
	}
}

/// A block to predict: where it is in the picture, its size and the quarter sample vector.
nonisolated struct VC1Region {
	var x: Int
	var y: Int
	var width: Int
	var height: Int
	var mvX: Int
	var mvY: Int
}

nonisolated struct VC1Interpolator {
	private var tile = [Int32](repeating: 0, count: 20 * 20)
	private var middle = [Int32](repeating: 0, count: 20 * 20)

	private static let taps: [[Int32]] = [[0, 64, 0, 0], [-4, 53, 18, -3], [-1, 9, 9, -1], [-3, 18, 53, -4]]

	/// Writes the block of `region` predicted from `reference`, displaced by the quarter sample vector of the region.
	mutating func predict(from reference: VC1Reference, region: VC1Region, bicubic: Bool, rounding: Int,
	                      destination: UnsafeMutablePointer<UInt8>, destinationStride: Int) {
		let (x, y, width, height, mvX, mvY) = (region.x, region.y, region.width, region.height, region.mvX, region.mvY)
		let (source, stride, limitX) = (reference.base, reference.stride, reference.limitX)
		let fx = mvX & 3
		let fy = mvY & 3
		let ix = x + (mvX >> 2)
		let iy = y + (mvY >> 2)
		let tw = width + 3
		let th = height + 3
		for r in 0..<th {
			let row = source + reference.line(iy - 1 + r) * stride
			for c in 0..<tw { tile[r * tw + c] = Int32(row[min(max(ix - 1 + c, 0), limitX)]) }
		}
		if fx == 0 && fy == 0 {
			for r in 0..<height {
				for c in 0..<width { destination[r * destinationStride + c] = UInt8(truncatingIfNeeded: tile[(r + 1) * tw + c + 1]) }
			}
		} else if !bicubic {
			let wx = Int32(fx), wy = Int32(fy)
			let round = Int32(8 - rounding)
			for r in 0..<height {
				for c in 0..<width {
					let tl = tile[(r + 1) * tw + c + 1], tr = tile[(r + 1) * tw + c + 2]
					let bl = tile[(r + 2) * tw + c + 1], br = tile[(r + 2) * tw + c + 2]
					let v = ((4 - wx) * (4 - wy) * tl + wx * (4 - wy) * tr + (4 - wx) * wy * bl + wx * wy * br + round) >> 4
					destination[r * destinationStride + c] = UInt8(truncatingIfNeeded: v)
				}
			}
		} else if fy == 0 {
			let t = Self.taps[fx]
			let half = fx == 2
			let add = Int32((half ? 8 : 32) - rounding)
			let shift: Int32 = half ? 4 : 6
			for r in 0..<height {
				for c in 0..<width {
					let o = (r + 1) * tw + c
					let s = t[0] * tile[o] + t[1] * tile[o + 1] + t[2] * tile[o + 2] + t[3] * tile[o + 3]
					destination[r * destinationStride + c] = Self.clip((s + add) >> shift)
				}
			}
		} else if fx == 0 {
			let t = Self.taps[fy]
			let half = fy == 2
			let add = Int32((half ? 8 : 32) - (1 - rounding))
			let shift: Int32 = half ? 4 : 6
			for r in 0..<height {
				for c in 0..<width {
					let o = r * tw + c + 1
					let s = t[0] * tile[o] + t[1] * tile[o + tw] + t[2] * tile[o + 2 * tw] + t[3] * tile[o + 3 * tw]
					destination[r * destinationStride + c] = Self.clip((s + add) >> shift)
				}
			}
		} else {
			let shiftV: Int32 = fx == 2 && fy == 2 ? 1 : (fx != 2 && fy != 2 ? 5 : 3)
			let tv = Self.taps[fy]
			let th2 = Self.taps[fx]
			let addV = (Int32(1) << (shiftV - 1)) - 1 + Int32(rounding)
			for r in 0..<height {
				for c in 0..<tw {
					let o = r * tw + c
					let s = tv[0] * tile[o] + tv[1] * tile[o + tw] + tv[2] * tile[o + 2 * tw] + tv[3] * tile[o + 3 * tw]
					middle[r * tw + c] = (s + addV) >> shiftV
				}
			}
			let addH = Int32(64 - rounding)
			for r in 0..<height {
				for c in 0..<width {
					let o = r * tw + c
					let s = th2[0] * middle[o] + th2[1] * middle[o + 1] + th2[2] * middle[o + 2] + th2[3] * middle[o + 3]
					destination[r * destinationStride + c] = Self.clip((s + addH) >> 7)
				}
			}
		}
	}

	private static func clip(_ v: Int32) -> UInt8 { UInt8(truncatingIfNeeded: max(0, min(255, v))) }
}
