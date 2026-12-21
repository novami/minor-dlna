import Foundation

/// The inverse transforms of annex A of SMPTE ST 421: 8x8, 8x4, 4x8 and 4x4 on blocks of 64 coefficients in rows of 8.
nonisolated enum VC1Transform {
	/// Transforms `width` x `height` coefficients of a block of 64 in place, the result has the 10 bit range of the specification.
	static func inverse(_ block: inout [Int32], width: Int, height: Int) {
		block.withUnsafeMutableBufferPointer { if let base = $0.baseAddress { inverse(base, width: width, height: height) } }
	}

	private static func inverse(_ block: UnsafeMutablePointer<Int32>, width: Int, height: Int) {
		if width == 8 {
			for r in 0..<height { eightRow(block + r * 8) }
		} else {
			for r in 0..<height { four(block + r * 8, 1, add: 4, shift: 3) }
		}
		if height == 4 {
			for c in 0..<width { four(block + c, 8, add: 64, shift: 7) }
		} else if width == 8 {
			eightColumns(block)
		} else {
			// The right half of the block is not part of a 4x8 transform and stays as it was.
			let raw = UnsafeMutableRawPointer(block)
			eightColumns(raw, lanes: SIMD4<Int32>.self)
		}
	}

	/// The basis vectors of the 8 point transform: what each coefficient adds to the eight results.
	private static let basis: (SIMD8<Int32>, SIMD8<Int32>, SIMD8<Int32>, SIMD8<Int32>, SIMD8<Int32>, SIMD8<Int32>, SIMD8<Int32>, SIMD8<Int32>) = (
		SIMD8(12, 12, 12, 12, 12, 12, 12, 12), SIMD8(16, 15, 9, 4, -4, -9, -15, -16),
		SIMD8(16, 6, -6, -16, -16, -6, 6, 16), SIMD8(15, -4, -16, -9, 9, 16, 4, -15),
		SIMD8(12, -12, -12, 12, 12, -12, -12, 12), SIMD8(9, -16, 4, 15, -15, -4, 16, -9),
		SIMD8(6, -16, 16, -6, -6, 16, -16, 6), SIMD8(4, -9, 15, -16, 16, -15, 9, -4)
	)

	/// The first pass over one row; most rows of a block hold no or only a few coefficients.
	private static func eightRow(_ p: UnsafeMutablePointer<Int32>) {
		let raw = UnsafeMutableRawPointer(p)
		let row = raw.loadUnaligned(as: SIMD8<Int32>.self)
		if row == .zero { return }
		var sum = basis.0 &* row[0] &+ 4
		if row[1] != 0 { sum &+= basis.1 &* row[1] }
		if row[2] != 0 { sum &+= basis.2 &* row[2] }
		if row[3] != 0 { sum &+= basis.3 &* row[3] }
		if row[4] != 0 { sum &+= basis.4 &* row[4] }
		if row[5] != 0 { sum &+= basis.5 &* row[5] }
		if row[6] != 0 { sum &+= basis.6 &* row[6] }
		if row[7] != 0 { sum &+= basis.7 &* row[7] }
		raw.storeBytes(of: sum &>> 3, as: SIMD8<Int32>.self)
	}

	/// The second pass, all eight columns at once.
	private static func eightColumns(_ block: UnsafeMutablePointer<Int32>) {
		eightColumns(UnsafeMutableRawPointer(block), lanes: SIMD8<Int32>.self)
	}

	/// The second pass over as many neighbouring columns as the vector has lanes.
	@inline(__always)
	private static func eightColumns<V: SIMD<Int32>>(_ raw: UnsafeMutableRawPointer, lanes: V.Type) where V.Scalar == Int32 {
		func load(_ row: Int) -> V { raw.loadUnaligned(fromByteOffset: row * 32, as: V.self) }
		func store(_ row: Int, _ value: V) { raw.storeBytes(of: value &>> 7, toByteOffset: row * 32, as: V.self) }
		let c0 = load(0), c1 = load(1), c2 = load(2), c3 = load(3), c4 = load(4), c5 = load(5), c6 = load(6), c7 = load(7)
		let a = (c0 &+ c4) &* 12 &+ 64, b = (c0 &- c4) &* 12 &+ 64
		let e0 = a &+ c2 &* 16 &+ c6 &* 6
		let e3 = a &- c2 &* 16 &- c6 &* 6
		let e1 = b &+ c2 &* 6 &- c6 &* 16
		let e2 = b &- c2 &* 6 &+ c6 &* 16
		let o0 = c1 &* 16 &+ c3 &* 15 &+ c5 &* 9 &+ c7 &* 4
		let o1 = c1 &* 15 &- c3 &* 4 &- c5 &* 16 &- c7 &* 9
		let o2 = c1 &* 9 &- c3 &* 16 &+ c5 &* 4 &+ c7 &* 15
		let o3 = c1 &* 4 &- c3 &* 9 &+ c5 &* 15 &- c7 &* 16
		store(0, e0 &+ o0)
		store(1, e1 &+ o1)
		store(2, e2 &+ o2)
		store(3, e3 &+ o3)
		store(4, e3 &- o3 &+ 1)
		store(5, e2 &- o2 &+ 1)
		store(6, e1 &- o1 &+ 1)
		store(7, e0 &- o0 &+ 1)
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
