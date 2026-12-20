import Foundation

/// A decoded picture as three planes, the size rounded up to whole macroblocks.
nonisolated final class MPEG4Picture {
	let width: Int, height: Int // luma, a multiple of 16
	var y: [UInt8], u: [UInt8], v: [UInt8]
	var pts: Int64 = 0

	init(width: Int, height: Int) {
		self.width = width
		self.height = height
		y = [UInt8](repeating: 0, count: width * height)
		u = [UInt8](repeating: 128, count: width * height / 4)
		v = [UInt8](repeating: 128, count: width * height / 4)
	}

	func copy() -> MPEG4Picture {
		let c = MPEG4Picture(width: width, height: height)
		c.y = y
		c.u = u
		c.v = v
		c.pts = pts
		return c
	}
}

/// Inverse DCT and dequantisation of 8x8 blocks.
nonisolated enum MPEG4Transform {
	private static let basis: [Float] = {
		var m = [Float](repeating: 0, count: 64)
		for u in 0..<8 {
			for x in 0..<8 {
				let c: Double = u == 0 ? 1 / 2.0.squareRoot() : 1
				m[u * 8 + x] = Float(c / 2 * cos(Double((2 * x + 1) * u) * Double.pi / 16))
			}
		}
		return m
	}()

	/// The inverse transform of coefficients in raster order, rounded to integers.
	static func idct(_ coefficients: [Int32], into out: inout [Int32]) {
		// Only the DC: a flat block.
		var acZero = true
		for i in 1..<64 where coefficients[i] != 0 {
			acZero = false
			break
		}
		if acZero {
			let v = Int32((Float(coefficients[0]) / 8).rounded())
			for i in 0..<64 { out[i] = v }
			return
		}
		var tmp = [Float](repeating: 0, count: 64)
		basis.withUnsafeBufferPointer { b in
			coefficients.withUnsafeBufferPointer { f in
				tmp.withUnsafeMutableBufferPointer { t in
					for v in 0..<8 {
						for x in 0..<8 {
							var s: Float = 0
							for u in 0..<8 { s += Float(f[u * 8 + v]) * b[u * 8 + x] }
							t[x * 8 + v] = s
						}
					}
					out.withUnsafeMutableBufferPointer { o in
						for x in 0..<8 {
							for y in 0..<8 {
								var s: Float = 0
								for v in 0..<8 { s += t[x * 8 + v] * b[v * 8 + y] }
								o[x * 8 + y] = Int32(s.rounded())
							}
						}
					}
				}
			}
		}
	}
}
