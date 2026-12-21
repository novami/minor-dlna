import Foundation

/// The inverse transforms of annex A of SMPTE ST 421: 8x8, 8x4, 4x8 and 4x4 on blocks of 64 coefficients in rows of 8.
nonisolated enum VC1Transform {
	/// Transforms `width` x `height` coefficients of a block of 64 in place, the result has the 10 bit range of the specification.
	static func inverse(_ block: inout [Int32], width: Int, height: Int) {
		block.withUnsafeMutableBufferPointer { if let base = $0.baseAddress { inverse(base, width: width, height: height) } }
	}

	private static func inverse(_ block: UnsafeMutablePointer<Int32>, width: Int, height: Int) {
		for r in 0..<height {
			let row = block + r * 8
			if width == 8 { eight(row, 1, add: 4, shift: 3, extra: 0) } else { four(row, 1, add: 4, shift: 3) }
		}
		for c in 0..<width {
			if height == 8 { eight(block + c, 8, add: 64, shift: 7, extra: 1) } else { four(block + c, 8, add: 64, shift: 7) }
		}
	}

	private static func eight(_ p: UnsafeMutablePointer<Int32>, _ s: Int, add: Int32, shift: Int32, extra: Int32) {
		let c0 = p[0], c1 = p[s], c2 = p[2 * s], c3 = p[3 * s], c4 = p[4 * s], c5 = p[5 * s], c6 = p[6 * s], c7 = p[7 * s]
		let a = 12 * (c0 + c4) + add, b = 12 * (c0 - c4) + add
		let e0 = a + 16 * c2 + 6 * c6
		let e3 = a - 16 * c2 - 6 * c6
		let e1 = b + 6 * c2 - 16 * c6
		let e2 = b - 6 * c2 + 16 * c6
		let o0 = 16 * c1 + 15 * c3 + 9 * c5 + 4 * c7
		let o1 = 15 * c1 - 4 * c3 - 16 * c5 - 9 * c7
		let o2 = 9 * c1 - 16 * c3 + 4 * c5 + 15 * c7
		let o3 = 4 * c1 - 9 * c3 + 15 * c5 - 16 * c7
		p[0] = (e0 + o0) >> shift
		p[s] = (e1 + o1) >> shift
		p[2 * s] = (e2 + o2) >> shift
		p[3 * s] = (e3 + o3) >> shift
		p[4 * s] = (e3 - o3 + extra) >> shift
		p[5 * s] = (e2 - o2 + extra) >> shift
		p[6 * s] = (e1 - o1 + extra) >> shift
		p[7 * s] = (e0 - o0 + extra) >> shift
	}

	private static func four(_ p: UnsafeMutablePointer<Int32>, _ s: Int, add: Int32, shift: Int32) {
		let c0 = p[0], c1 = p[s], c2 = p[2 * s], c3 = p[3 * s]
		let a = 17 * (c0 + c2) + add, b = 17 * (c0 - c2) + add
		p[0] = (a + 22 * c1 + 10 * c3) >> shift
		p[s] = (b + 10 * c1 - 22 * c3) >> shift
		p[2 * s] = (b - 10 * c1 + 22 * c3) >> shift
		p[3 * s] = (a - 22 * c1 - 10 * c3) >> shift
	}
}
