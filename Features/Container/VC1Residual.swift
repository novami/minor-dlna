import Foundation

nonisolated extension VC1Decoder {
	// MARK: Motion compensation

	var advanced: Bool { sequence?.profile == .advanced }

	func pullBack(_ mv: Int, position: Int, extent: Int, margin: Int) -> Int {
		let p = position + (mv >> 2)
		if p < -margin { return ((-margin - position) << 2) + (mv & 3) }
		if p > extent { return ((extent - position) << 2) + (mv & 3) }
		return mv
	}

	/// Predicts the luma samples of the 1-MV macroblock and its color difference samples.
	func predictWhole(mbX: Int, mbY: Int, _ v: (Int, Int)) {
		let (mx, my) = advanced ? v : (pullBack(v.0, position: mbX * 16, extent: mbW * 16, margin: 16),
			pullBack(v.1, position: mbY * 16, extent: mbH * 16, margin: 16))
		predictPlane(0, x: mbX * 16, y: mbY * 16, size: 16, mvX: mx, mvY: my)
		predictChroma(mbX: mbX, mbY: mbY, v)
	}

	/// One 8x8 luma block of a 4-MV macroblock at luma sample position (x, y).
	func predictBlock(mbX: Int, mbY: Int, block: Int, _ v: (Int, Int), x: Int, y: Int) {
		let (mx, my) = advanced ? v : (pullBack(v.0, position: mbX * 16, extent: mbW * 16, margin: 16),
			pullBack(v.1, position: mbY * 16, extent: mbH * 16, margin: 16))
		predictPlane(0, x: x, y: y, size: 8, mvX: mx, mvY: my)
	}

	/// Both color difference blocks from the luma vector (the median of the inter blocks for 4-MV).
	func predictChroma(mbX: Int, mbY: Int, _ luma: (Int, Int)) {
		let rounding = [0, 0, 0, 1]
		var cx = (luma.0 + rounding[luma.0 & 3]) >> 1
		var cy = (luma.1 + rounding[luma.1 & 3]) >> 1
		if sequence?.fastUVMC == true {
			cx -= cx % 2
			cy -= cy % 2
		}
		if !advanced {
			cx = pullBack(cx, position: mbX * 8, extent: mbW * 8, margin: 8)
			cy = pullBack(cy, position: mbY * 8, extent: mbH * 8, margin: 8)
		}
		chromaMotionX[mbY * mbW + mbX] = Int16(truncatingIfNeeded: cx)
		chromaMotionY[mbY * mbW + mbX] = Int16(truncatingIfNeeded: cy)
		predictPlane(1, x: mbX * 8, y: mbY * 8, size: 8, mvX: cx, mvY: cy)
		predictPlane(2, x: mbX * 8, y: mbY * 8, size: 8, mvX: cx, mvY: cy)
	}

	private func predictPlane(_ plane: Int, x: Int, y: Int, size: Int, mvX: Int, mvY: Int) {
		let stride = plane == 0 ? current.yStride : current.cStride
		let block = VC1Region(x: x, y: y, width: size, height: size, mvX: mvX, mvY: mvY)
		current.withPlane(plane) { interpolate(plane, block, from: source, into: $0 + y * stride + x, stride: stride) }
	}

	/// Interpolates a block of the plane from the reference frame into `destination`.
	func interpolate(_ plane: Int, _ block: VC1Region, from frame: VC1Frame, into destination: UnsafeMutablePointer<UInt8>, stride destinationStride: Int,
	                 parity: Int? = nil) {
		guard let seq = sequence else { return }
		let limitX = (advanced ? (plane == 0 ? seq.width : (seq.width + 1) / 2) : (plane == 0 ? mbW * 16 : mbW * 8)) - 1
		var limitY = (advanced ? (plane == 0 ? seq.height : (seq.height + 1) / 2) : (plane == 0 ? mbH * 16 : mbH * 8)) - 1
		if parity != nil { limitY = (limitY + 1) / 2 - 1 }
		let bicubic = plane == 0 && header.motion != .halfPelBilinear
		let rounding = header.rounding
		let frameStride = plane == 0 ? frame.yStride : frame.cStride
		let stride = parity == nil ? frameStride : 2 * frameStride
		let src = plane == 0 ? frame.y : (plane == 1 ? frame.u : frame.v)
		src.withUnsafeBufferPointer { s in
			guard let base = s.baseAddress else { return }
			let reference = VC1Reference(base: base + (parity ?? 0) * frameStride, stride: stride, limitX: limitX, limitY: limitY,
				fieldEdges: parity == nil && frame.interlaced)
			interpolator.predict(from: reference, region: block, bicubic: bicubic, rounding: rounding, destination: destination, destinationStride: destinationStride)
		}
	}

	// MARK: Inter blocks

	var seqUsesMacroblockTransform: Bool { sequence?.vstransform == true && !header.transformFrame }

	func readMacroblockTransform() throws -> VC1Syntax.TransformChoice {
		guard let c = VC1Syntax.macroblockTransform(&bits, pquant: header.pquant) else { throw VC1Error.corrupt }
		return c
	}

	func decodeInterBlocks(mbX: Int, mbY: Int, mquant: Int, coded: [Bool]) throws {
		var transform = VC1MacroblockTransform()
		if coded.contains(true) && seqUsesMacroblockTransform { transform.choice = try readMacroblockTransform() }
		for b in 0..<6 where coded[b] { try decodeInterBlock(blockPosition(mbX: mbX, mbY: mbY, b), mquant: mquant, transform: &transform) }
	}

	private func subblockPattern(type: Int) throws -> Int {
		if type == 3 {
			guard let p = VC1Syntax.fourByFourPattern(&bits, pquant: header.pquant) else { throw VC1Error.corrupt }
			return p
		}
		return VC1Syntax.halfPattern(&bits)
	}

	func decodeInterBlock(_ position: VC1BlockPosition, mquant: Int, transform: inout VC1MacroblockTransform) throws {
		var type = 0
		var pattern = 0
		if sequence?.vstransform != true {
			type = 0
		} else if header.transformFrame {
			type = header.transformType
			if type != 0 { pattern = try subblockPattern(type: type) }
		} else if let first = transform.choice {
			if transform.first {
				type = first.type
				pattern = type == 3 ? try subblockPattern(type: 3) : first.pattern
			} else if first.perMacroblock {
				type = first.type
				if type != 0 { pattern = try subblockPattern(type: type) }
			} else {
				guard let c = VC1Syntax.blockTransform(&bits, pquant: header.pquant) else { throw VC1Error.corrupt }
				type = c.type
				pattern = type == 3 ? try subblockPattern(type: 3) : c.pattern
			}
		}
		transform.first = false
		let blockId = blockIndex(position)
		blockType[blockId] = UInt8(type)
		switch type {
		case 0: blockQuad[blockId] = 0xF
		case 1: blockQuad[blockId] = (pattern & 1 == 1 ? 0x3 : 0) | (pattern & 2 == 2 ? 0xC : 0)
		case 2: blockQuad[blockId] = (pattern & 1 == 1 ? 0x5 : 0) | (pattern & 2 == 2 ? 0xA : 0)
		default:
			// The pattern has the first quadrant in its highest bit, the mask in its lowest.
			var quad = 0
			for i in 0..<4 { quad |= (pattern >> (3 - i) & 1) << i }
			blockQuad[blockId] = UInt8(quad)
		}
		let set = codingSet(index: header.acIndexChroma, intra: false)
		let isAdvanced = advanced
		let interlaced = header.frameInterlace || header.fieldPair
		switch type {
		case 0:
			try addSubblock(position, set: set, mquant: mquant, scan: interlaced ? VC1Tables.interlace8x8 : VC1Tables.inter8x8, width: 8, height: 8, dx: 0, dy: 0)
		case 1:
			let scan = interlaced ? VC1Tables.interlace8x4 : (isAdvanced ? VC1Tables.progressive8x4 : VC1Tables.inter8x4)
			for s in 0..<2 where (pattern >> s) & 1 == 1 {
				try addSubblock(position, set: set, mquant: mquant, scan: scan, width: 8, height: 4, dx: 0, dy: s * 4)
			}
		case 2:
			let scan = interlaced ? VC1Tables.interlace4x8 : (isAdvanced ? VC1Tables.progressive4x8 : VC1Tables.inter4x8)
			for s in 0..<2 where (pattern >> s) & 1 == 1 {
				try addSubblock(position, set: set, mquant: mquant, scan: scan, width: 4, height: 8, dx: s * 4, dy: 0)
			}
		default:
			for s in 0..<4 where (pattern >> (3 - s)) & 1 == 1 {
				try addSubblock(position, set: set, mquant: mquant, scan: interlaced ? VC1Tables.interlace4x4 : VC1Tables.inter4x4, width: 4, height: 4, dx: (s & 1) * 4, dy: (s >> 1) * 4)
			}
		}
	}

	private func addSubblock(_ p: VC1BlockPosition, set: Int, mquant: Int, scan: [UInt8], width: Int, height: Int, dx: Int, dy: Int) throws {
		for i in 0..<64 { quantized[i] = 0 }
		try readCoefficients(set: set, start: 0, scan: scan, width: width, count: width * height)
		let double = Int32(doubleQuant(mquant))
		let scale = Int32(mquant)
		let nonUniform = !header.uniform
		for i in 0..<64 where quantized[i] != 0 {
			let q = quantized[i]
			quantized[i] = q * double + (nonUniform ? (q < 0 ? -scale : scale) : 0)
		}
		for i in 0..<64 { workspace[i] = quantized[i] }
		VC1Transform.inverse(&workspace, width: width, height: height)
		let stride = p.plane == 0 ? current.yStride : current.cStride
		let originX = p.x * 8 + dx
		workspace.withUnsafeBufferPointer { residual in
			current.withPlane(p.plane) { pixels in
				guard let residual = residual.baseAddress else { return }
				for r in 0..<height {
					Self.writeSamples(pixels + destinationRow(p, dy + r) * stride + originX, residual + r * 8, width: width, add: nil)
				}
			}
		}
	}

	/// Writes clipped samples of one line of 4 or 8: the residual added to the samples, or to `add` when it is given.
	@inline(__always)
	static func writeSamples(_ line: UnsafeMutablePointer<UInt8>, _ residual: UnsafePointer<Int32>, width: Int, add: Int32?) {
		let at = UnsafeMutableRawPointer(line)
		var v = SIMD8<Int32>(repeating: 0)
		if width == 8 {
			v = UnsafeRawPointer(residual).loadUnaligned(as: SIMD8<Int32>.self)
		} else {
			v.lowHalf = UnsafeRawPointer(residual).loadUnaligned(as: SIMD4<Int32>.self)
		}
		if let add {
			v &+= SIMD8<Int32>(repeating: add)
		} else {
			var samples = SIMD8<UInt8>(repeating: 0)
			if width == 8 {
				samples = at.loadUnaligned(as: SIMD8<UInt8>.self)
			} else {
				samples.lowHalf = at.loadUnaligned(as: SIMD4<UInt8>.self)
			}
			v &+= SIMD8<Int32>(truncatingIfNeeded: samples)
		}
		let out = SIMD8<UInt8>(truncatingIfNeeded: v.clamped(lowerBound: SIMD8(repeating: 0), upperBound: SIMD8(repeating: 255)))
		if width == 8 {
			at.storeBytes(of: out, as: SIMD8<UInt8>.self)
		} else {
			at.storeBytes(of: out.lowHalf, as: SIMD4<UInt8>.self)
		}
	}
}
