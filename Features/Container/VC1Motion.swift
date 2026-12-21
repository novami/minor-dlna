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
	private typealias Lanes = SIMD8<Int16>

	/// Edge repeated samples of a block that reaches beyond the reference.
	private var tile = [UInt8](repeating: 0, count: 32 * 24)
	/// Output of the vertical pass of the two dimensional bicubic filter.
	private var middle = [Int16](repeating: 0, count: 32 * 24)

	private static let taps: [(Int16, Int16, Int16, Int16)] = [(0, 64, 0, 0), (-4, 53, 18, -3), (-1, 9, 9, -1), (-3, 18, 53, -4)]

	/// Writes the block of `region` predicted from `reference`, displaced by the quarter sample vector of the region.
	/// The filters work on 8 samples at a time, so `region.width` is 4 or a multiple of 8.
	mutating func predict(from reference: VC1Reference, region: VC1Region, bicubic: Bool, rounding: Int,
	                      destination: UnsafeMutablePointer<UInt8>, destinationStride: Int) {
		let fx = region.mvX & 3, fy = region.mvY & 3
		let ix = region.x + (region.mvX >> 2), iy = region.y + (region.mvY >> 2)
		let columns = (region.width + 7) & ~7
		let target = Target(base: destination, stride: destinationStride, width: region.width, height: region.height, columns: columns)
		let inside = ix >= 1 && iy >= 1 && ix + columns + 1 <= reference.limitX && iy + region.height + 1 <= reference.limitY
		tile.withUnsafeMutableBufferPointer { tile in
			middle.withUnsafeMutableBufferPointer { middle in
				guard let tile = tile.baseAddress, let middle = middle.baseAddress else { return }
				// `source` points to the sample at the integer position of the block.
				let source: UnsafePointer<UInt8>
				let stride: Int
				if inside {
					stride = reference.stride
					source = reference.base + iy * stride + ix
				} else {
					stride = 32
					for r in 0..<(region.height + 3) {
						let row = reference.base + reference.line(iy - 1 + r) * reference.stride
						for c in 0..<(columns + 3) { tile[r * 32 + c] = row[min(max(ix - 1 + c, 0), reference.limitX)] }
					}
					source = UnsafePointer(tile + 33)
				}
				if fx == 0 && fy == 0 {
					Self.copy(source, stride, to: target)
				} else if !bicubic {
					Self.bilinear(source, stride, fraction: (fx, fy), rounding: rounding, to: target)
				} else if fy == 0 {
					Self.oneDimension(source, stride, step: 1, fraction: fx, bias: (fx == 2 ? 8 : 32) - rounding, to: target)
				} else if fx == 0 {
					Self.oneDimension(source, stride, step: stride, fraction: fy, bias: (fy == 2 ? 8 : 32) - (1 - rounding), to: target)
				} else {
					Self.twoDimensions(source, stride, fraction: (fx, fy), rounding: rounding, middle: middle, to: target)
				}
			}
		}
	}

	private struct Target {
		let base: UnsafeMutablePointer<UInt8>
		let stride: Int
		let width: Int
		let height: Int
		let columns: Int

		/// Clips 8 samples to the sample range and writes those that belong to the block.
		@inline(__always)
		func store(_ v: Lanes, _ c: Int, _ r: Int) {
			let clipped = v.clamped(lowerBound: Lanes(repeating: 0), upperBound: Lanes(repeating: 255))
			let samples = SIMD8<UInt8>(truncatingIfNeeded: clipped)
			let at = UnsafeMutableRawPointer(base + r * stride + c)
			if width == 4 {
				at.storeBytes(of: samples.lowHalf, as: SIMD4<UInt8>.self)
			} else {
				at.storeBytes(of: samples, as: SIMD8<UInt8>.self)
			}
		}
	}

	@inline(__always)
	private static func load(_ p: UnsafePointer<UInt8>) -> Lanes {
		Lanes(truncatingIfNeeded: UnsafeRawPointer(p).loadUnaligned(as: SIMD8<UInt8>.self))
	}

	private static func copy(_ source: UnsafePointer<UInt8>, _ stride: Int, to target: Target) {
		for r in 0..<target.height { memcpy(target.base + r * target.stride, source + r * stride, target.width) }
	}

	private static func bilinear(_ source: UnsafePointer<UInt8>, _ stride: Int, fraction: (x: Int, y: Int), rounding: Int, to target: Target) {
		let wx = Int16(fraction.x), wy = Int16(fraction.y)
		let topLeft = (4 - wx) &* (4 - wy), topRight = wx &* (4 - wy), bottomLeft = (4 - wx) &* wy, bottomRight = wx &* wy
		let round = Int16(8 - rounding)
		for r in 0..<target.height {
			for c in Swift.stride(from: 0, to: target.columns, by: 8) {
				let p = source + r * stride + c
				var v = load(p) &* topLeft &+ load(p + 1) &* topRight
				v &+= load(p + stride) &* bottomLeft &+ load(p + stride + 1) &* bottomRight
				target.store((v &+ round) &>> 4, c, r)
			}
		}
	}

	/// The bicubic filter along a row (`step` 1) or a column (`step` of one line).
	private static func oneDimension(_ source: UnsafePointer<UInt8>, _ stride: Int, step: Int, fraction: Int, bias: Int, to target: Target) {
		let t = taps[fraction]
		let add = Int16(bias)
		let shift: Int16 = fraction == 2 ? 4 : 6
		for r in 0..<target.height {
			for c in Swift.stride(from: 0, to: target.columns, by: 8) {
				let p = source + r * stride + c
				var v = load(p - step) &* t.0 &+ load(p) &* t.1
				v &+= load(p + step) &* t.2 &+ load(p + 2 * step) &* t.3
				target.store((v &+ add) &>> shift, c, r)
			}
		}
	}

	private static func twoDimensions(_ source: UnsafePointer<UInt8>, _ stride: Int, fraction: (x: Int, y: Int), rounding: Int,
	                                  middle: UnsafeMutablePointer<Int16>, to target: Target) {
		let shift: Int16 = fraction.x == 2 && fraction.y == 2 ? 1 : (fraction.x != 2 && fraction.y != 2 ? 5 : 3)
		let v = taps[fraction.y]
		let add = (Int16(1) << (shift - 1)) - 1 + Int16(rounding)
		// 3 columns more than the block, the last group of 8 overlaps the one before.
		let last = target.columns - 5
		for r in 0..<target.height {
			var c = 0
			while true {
				let p = source + r * stride + c - 1
				var s = load(p - stride) &* v.0 &+ load(p) &* v.1
				s &+= load(p + stride) &* v.2 &+ load(p + 2 * stride) &* v.3
				UnsafeMutableRawPointer(middle + r * 32 + c).storeBytes(of: (s &+ add) &>> shift, as: Lanes.self)
				if c == last { break }
				c = min(c + 8, last)
			}
		}
		// The horizontal pass exceeds 16 bits.
		let h = taps[fraction.x]
		let h0 = Int32(h.0), h1 = Int32(h.1), h2 = Int32(h.2), h3 = Int32(h.3)
		let round = Int32(64 - rounding)
		for r in 0..<target.height {
			for c in Swift.stride(from: 0, to: target.columns, by: 8) {
				let p = UnsafeRawPointer(middle + r * 32 + c)
				func wide(_ i: Int) -> SIMD8<Int32> { SIMD8<Int32>(truncatingIfNeeded: p.loadUnaligned(fromByteOffset: 2 * i, as: Lanes.self)) }
				var s = wide(0) &* h0 &+ wide(1) &* h1
				s &+= wide(2) &* h2 &+ wide(3) &* h3
				target.store(Lanes(truncatingIfNeeded: (s &+ round) &>> 7), c, r)
			}
		}
	}
}
