import Foundation

/// The macroblock layer and motion compensation of P and B field pictures (10.3 and 10.4).
nonisolated extension VC1Decoder {
	private static let mixedModes = VC1InterlaceTables.mixedMBMode.map { VC1VLC($0) }
	private static let oneVectorModes = VC1InterlaceTables.oneMVMBMode.map { VC1VLC($0) }
	private static let twoReferenceVectors = VC1InterlaceTables.twoReferenceMV.map { VC1VLC($0) }

	private enum Direction { case forward, backward, interpolated, direct }

	/// MBMODE (Tables 111 and 112).
	private struct Mode {
		var intra: Bool
		var fourVectors: Bool
		var hasPattern: Bool
		var hasVector: Bool

		init(_ symbol: Int) {
			intra = symbol < 2
			fourVectors = symbol >= 6
			hasPattern = intra ? symbol == 1 : (fourVectors ? symbol == 7 : symbol >= 4)
			hasVector = symbol == 3 || symbol == 5
		}
	}

	private struct Vector {
		var v = (0, 0)
		var opposite = false
	}

	private struct Difference {
		var dx = 0
		var dy = 0
		/// The non dominant predictor is used.
		var other = false
	}

	// MARK: Pictures

	func decodePredictedField(_ seq: VC1Sequence) throws {
		startField()
		let scale = header.twoReferences ? VC1FieldScale.forward(secondField: header.secondField, distance: header.referenceDistance) : nil
		for mbY in 0..<mbH {
			for mbX in 0..<mbW {
				try decodePredictedFieldMacroblock(mbX: mbX, mbY: mbY, scale: scale)
				if bits.overrun { throw VC1Error.corrupt }
			}
		}
	}

	func decodeBidirectionalField(_ seq: VC1Sequence) throws {
		guard let later = reference, previousAnchor != nil else { throw VC1Error.corrupt }
		startField()
		scaleFactor = bidirectionalScale()
		let forward = (scaleFactor * later.referenceDistance) >> 8
		let backward = max(0, later.referenceDistance - forward - 1)
		// The second field takes Table 113 backwards: the later anchor is scaled as seen from a first field.
		let scales = (VC1FieldScale.forward(secondField: header.secondField, distance: forward),
			header.secondField ? VC1FieldScale.forward(secondField: false, distance: backward) : VC1FieldScale.backwardFirst(distance: backward))
		for mbY in 0..<mbH {
			for mbX in 0..<mbW {
				try decodeBidirectionalFieldMacroblock(mbX: mbX, mbY: mbY, scales: scales)
				if bits.overrun { throw VC1Error.corrupt }
			}
		}
	}

	private func startField() {
		contextFields = (VC1FieldMotion(blocks: lumaW * mbH * 2, macroblocks: mbW * mbH), VC1FieldMotion(blocks: lumaW * mbH * 2, macroblocks: mbW * mbH))
		chromaOpposite = [Bool](repeating: false, count: mbW * mbH)
	}

	// MARK: Macroblocks

	private func readFieldMode() throws -> Mode {
		let table = header.motion == .mixed ? Self.mixedModes[header.mbModeTable] : Self.oneVectorModes[header.mbModeTable]
		guard let symbol = table.read(&bits) else { throw VC1Error.corrupt }
		return Mode(symbol)
	}

	private func decodeIntraFieldMacroblock(mbX: Int, mbY: Int, _ mode: Mode) throws {
		for i in 0..<4 { storeIntraBlockMark(bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1)) }
		setMacroblockIntra(mbX: mbX, mbY: mbY, chroma: true)
		let mquant = macroblockQuantizer(x: mbX, y: mbY)
		let acPred = bits.flag()
		let cbp = mode.hasPattern ? try readInterlaceCBP() : 0
		try decodeIntraMacroblock(mbX: mbX, mbY: mbY, mquant: mquant, cbp: cbp, acPred: acPred, inPicture: true)
	}

	private func residualField(mbX: Int, mbY: Int, _ mode: Mode) throws {
		let cbp = mode.hasPattern ? try readInterlaceCBP() : 0
		guard cbp != 0 else { return }
		let mquant = macroblockQuantizer(x: mbX, y: mbY)
		try decodeInterBlocks(mbX: mbX, mbY: mbY, mquant: mquant, coded: (0..<6).map { (cbp >> (5 - $0)) & 1 == 1 })
	}

	private func decodePredictedFieldMacroblock(mbX: Int, mbY: Int, scale: VC1FieldScale?) throws {
		let mode = try readFieldMode()
		if mode.intra { try decodeIntraFieldMacroblock(mbX: mbX, mbY: mbY, mode); return }
		setMacroblockIntra(mbX: mbX, mbY: mbY, chroma: false)
		var vectors: [Vector] = []
		if mode.fourVectors {
			contextFields.0.fourVectors[mbY * mbW + mbX] = true
			guard let pattern = Self.fourBlockPattern[header.fourMVBPTable].read(&bits) else { throw VC1Error.corrupt }
			for i in 0..<4 {
				let difference = (pattern >> (3 - i)) & 1 == 1 ? try readFieldDifference() : Difference()
				let v = fieldVector(contextFields.0, bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1), whole: false, scale: scale, difference, hybrid: true)
				contextFields.0.set((mbY * 2 + (i >> 1)) * lumaW + mbX * 2 + (i & 1), v.v, opposite: v.opposite)
				vectors.append(v)
			}
		} else {
			let difference = mode.hasVector ? try readFieldDifference() : Difference()
			let v = fieldVector(contextFields.0, bx: mbX * 2, by: mbY * 2, whole: true, scale: scale, difference, hybrid: true)
			store(&contextFields.0, mbX: mbX, mbY: mbY, v)
			vectors = [v]
		}
		keepVectors(contextFields.0, mbX: mbX, mbY: mbY)
		let chroma = chromaVector(vectors)
		chromaMotionX[mbY * mbW + mbX] = Int16(truncatingIfNeeded: chroma.v.0)
		chromaMotionY[mbY * mbW + mbX] = Int16(truncatingIfNeeded: chroma.v.1)
		chromaOpposite[mbY * mbW + mbX] = chroma.opposite
		compensateMacroblock(mbX: mbX, mbY: mbY, from: source, vectors, chroma)
		try residualField(mbX: mbX, mbY: mbY, mode)
	}

	private func decodeBidirectionalFieldMacroblock(mbX: Int, mbY: Int, scales: (VC1FieldScale, VC1FieldScale)) throws {
		let index = mbY * mbW + mbX
		let mode = try readFieldMode()
		if mode.intra { try decodeIntraFieldMacroblock(mbX: mbX, mbY: mbY, mode); return }
		setMacroblockIntra(mbX: mbX, mbY: mbY, chroma: false)
		var direction = Direction.forward
		if !(header.forwardBlocks?[index] ?? bits.flag()) {
			if mode.fourVectors || !bits.flag() {
				direction = .backward
			} else {
				direction = bits.flag() ? .interpolated : .direct
			}
		}
		let second = direction == .interpolated && bits.flag()
		var forward: [Vector] = []
		var backward: [Vector] = []
		let bx = mbX * 2, by = mbY * 2
		if direction == .direct {
			let (f, b) = directFieldVectors(mbX: mbX, mbY: mbY)
			store(&contextFields.0, mbX: mbX, mbY: mbY, f)
			store(&contextFields.1, mbX: mbX, mbY: mbY, b)
			(forward, backward) = ([f], [b])
		} else if mode.fourVectors {
			guard let pattern = Self.fourBlockPattern[header.fourMVBPTable].read(&bits) else { throw VC1Error.corrupt }
			let isForward = direction == .forward
			var decoded: [Vector] = []
			for i in 0..<4 {
				let difference = (pattern >> (3 - i)) & 1 == 1 ? try readFieldDifference() : Difference()
				let context = isForward ? contextFields.0 : contextFields.1
				let v = fieldVector(context, bx: bx + (i & 1), by: by + (i >> 1), whole: false, scale: isForward ? scales.0 : scales.1, difference, hybrid: false)
				let at = (by + (i >> 1)) * lumaW + bx + (i & 1)
				if isForward { contextFields.0.set(at, v.v, opposite: v.opposite) } else { contextFields.1.set(at, v.v, opposite: v.opposite) }
				decoded.append(v)
			}
			if isForward {
				forward = decoded
				fill(&contextFields.1, mbX: mbX, mbY: mbY, scale: scales.1)
			} else {
				backward = decoded
				fill(&contextFields.0, mbX: mbX, mbY: mbY, scale: scales.0)
			}
		} else {
			let first = mode.hasVector ? try readFieldDifference() : Difference()
			let other = second ? try readFieldDifference() : Difference()
			if direction == .backward {
				fill(&contextFields.0, mbX: mbX, mbY: mbY, scale: scales.0)
			} else {
				let v = fieldVector(contextFields.0, bx: bx, by: by, whole: true, scale: scales.0, first, hybrid: false)
				store(&contextFields.0, mbX: mbX, mbY: mbY, v)
				forward = [v]
			}
			if direction == .forward {
				fill(&contextFields.1, mbX: mbX, mbY: mbY, scale: scales.1)
			} else {
				let v = fieldVector(contextFields.1, bx: bx, by: by, whole: true, scale: scales.1, direction == .backward ? first : other, hybrid: false)
				store(&contextFields.1, mbX: mbX, mbY: mbY, v)
				backward = [v]
			}
		}
		compensateBidirectional(mbX: mbX, mbY: mbY, forward: forward, backward: backward)
		try residualField(mbX: mbX, mbY: mbY, mode)
	}

	// MARK: Vectors

	/// MVDATA or BLKMVDATA with one (Figure 113) or two reference fields (Figure 114), in quarter samples.
	private func readFieldDifference() throws -> Difference {
		let halfPel = header.motion == .halfPel || header.motion == .halfPelBilinear ? 1 : 0
		let two = header.twoReferences
		let table = two ? Self.twoReferenceVectors[header.mvTable] : Self.oneReferenceVectors[header.mvTable]
		guard let index = table.read(&bits) else { throw VC1Error.corrupt }
		let offsets = [0, 1, 2, 4, 8, 16, 32, 64, 128]
		func signed(_ size: Int, _ offset: Int) -> Int {
			let val = bits.read(size)
			let sign = -(val & 1)
			return (sign ^ ((val >> 1) + offset)) - sign
		}
		var difference = Difference()
		if index == (two ? 125 : 71) {
			let (kx, ky) = Self.longBits[header.mvRange]
			difference.dx = bits.read(kx)
			difference.dy = bits.read(ky)
			if two {
				difference.other = difference.dy & 1 == 1
				difference.dy = (difference.dy + (difference.dy & 1)) >> 1
			}
		} else {
			let x = (index + 1) % 9, y = (index + 1) / 9
			if x != 0 { difference.dx = signed(x, offsets[x]) }
			if !two {
				if y != 0 { difference.dy = signed(y, offsets[y]) }
			} else {
				if y > 1 { difference.dy = signed(y / 2, offsets[y >> 1]) }
				difference.other = y & 1 == 1
			}
		}
		difference.dx <<= halfPel
		difference.dy <<= halfPel
		return difference
	}

	/// The predictor, hybrid prediction (Figure 120) and the differential of one vector.
	private func fieldVector(_ context: VC1FieldMotion, bx: Int, by: Int, whole: Bool, scale: VC1FieldScale?, _ difference: Difference, hybrid: Bool) -> Vector {
		let predictors = fieldPredictors(context, bx: bx, by: by, whole: whole, scale: scale)
		let opposite = header.twoReferences ? predictors.dominantOpposite != difference.other : !header.sameReference
		var p = opposite ? predictors.value.opposite : predictors.value.same
		if hybrid, let above = predictors.above, let left = predictors.left {
			let a = opposite ? above.opposite : above.same
			let c = opposite ? left.opposite : left.same
			if abs(p.0 - a.0) + abs(p.1 - a.1) > 32 || abs(p.0 - c.0) + abs(p.1 - c.1) > 32 { p = bits.flag() ? a : c }
		}
		let halfPel = header.motion == .halfPel || header.motion == .halfPelBilinear
		// Vectors wrap in the units of MVMODE: half sample pictures have twice the range in quarter samples.
		let wide = halfPel ? 2 : 1
		let rx = [256, 512, 2048, 4096][header.mvRange] * wide
		let ry = [128, 256, 512, 1024][header.mvRange] * wide / (header.twoReferences ? 2 : 1)
		let shift = header.parity == 1 && opposite ? (halfPel ? 2 : 1) : 0
		let x = ((p.0 + difference.dx + rx) & (2 * rx - 1)) - rx
		let y = ((p.1 + difference.dy - shift + ry) & (2 * ry - 1)) - ry + shift
		return Vector(v: (x, y), opposite: opposite)
	}

	private func store(_ context: inout VC1FieldMotion, mbX: Int, mbY: Int, _ v: Vector) {
		for i in 0..<4 { context.set((mbY * 2 + (i >> 1)) * lumaW + mbX * 2 + (i & 1), v.v, opposite: v.opposite) }
	}

	/// The context of the direction a B macroblock does not use takes its dominant predictor (10.4.6.1).
	private func fill(_ context: inout VC1FieldMotion, mbX: Int, mbY: Int, scale: VC1FieldScale) {
		let predictors = fieldPredictors(context, bx: mbX * 2, by: mbY * 2, whole: true, scale: scale)
		let opposite = predictors.dominantOpposite
		store(&context, mbX: mbX, mbY: mbY, Vector(v: opposite ? predictors.value.opposite : predictors.value.same, opposite: opposite))
	}

	/// The vectors of the macroblock as the loop filter reads them.
	private func keepVectors(_ context: VC1FieldMotion, mbX: Int, mbY: Int) {
		for i in 0..<4 {
			let at = (mbY * 2 + (i >> 1)) * lumaW + mbX * 2 + (i & 1)
			storeVector(bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1), (Int(context.x[at]), Int(context.y[at])))
		}
	}

	/// Figures 122 and 123, then FASTUVMC rounding.
	private func chromaVector(_ vectors: [Vector]) -> Vector {
		var luma = vectors[0]
		if vectors.count == 4 {
			let opposite = vectors.filter(\.opposite).count
			luma.opposite = opposite > 2
			let list = vectors.filter { $0.opposite == luma.opposite }.map(\.v)
			luma.v = (representative(list.map(\.0)), representative(list.map(\.1)))
		}
		var x = (luma.v.0 + [0, 0, 0, 1][luma.v.0 & 3]) >> 1
		var y = (luma.v.1 + [0, 0, 0, 1][luma.v.1 & 3]) >> 1
		if sequence?.fastUVMC == true {
			x -= x % 2
			y -= y % 2
		}
		return Vector(v: (x, y), opposite: luma.opposite)
	}

	/// The median of four or three values, the mean of two.
	private func representative(_ v: [Int]) -> Int {
		switch v.count {
		case 4: return (v[0] + v[1] + v[2] + v[3] - max(v[0], v[1], v[2], v[3]) - min(v[0], v[1], v[2], v[3])) / 2
		case 3: return max(min(v[0], v[1]), min(max(v[0], v[1]), v[2]))
		case 2: return (v[0] + v[1]) / 2
		default: return v.first ?? 0
		}
	}

	/// Direct mode from the co-located macroblock of the field of the same polarity of the later anchor (10.4.5.6).
	private func directFieldVectors(mbX: Int, mbY: Int) -> (Vector, Vector) {
		var colocated = Vector()
		if let motion = reference?.fields[header.parity] {
			let base = mbY * 2 * lumaW + mbX * 2
			if base + lumaW + 1 < motion.x.count && !motion.intra[base] {
				let blocks = motion.fourVectors[mbY * mbW + mbX] ? [base, base + 1, base + lumaW, base + lumaW + 1] : [base]
				let opposite = blocks.filter { motion.opposite[$0] }.count
				colocated.opposite = opposite > blocks.count - opposite
				let chosen = blocks.filter { motion.opposite[$0] == colocated.opposite }
				colocated.v = (representative(chosen.map { Int(motion.x[$0]) }), representative(chosen.map { Int(motion.y[$0]) }))
			}
		}
		let halfPel = header.motion == .halfPel || header.motion == .halfPelBilinear
		func scaled(_ v: Int, _ factor: Int) -> Int { halfPel ? 2 * ((v * factor + 255) >> 9) : (v * factor + 128) >> 8 }
		return (Vector(v: (scaled(colocated.v.0, scaleFactor), scaled(colocated.v.1, scaleFactor)), opposite: colocated.opposite),
			Vector(v: (scaled(colocated.v.0, scaleFactor - 256), scaled(colocated.v.1, scaleFactor - 256)), opposite: colocated.opposite))
	}

	// MARK: Motion compensation

	/// Predicts the lines of the current field from the reference field each vector points to.
	private func compensateField(_ plane: Int, x: Int, y: Int, size: Int, from frame: VC1Frame, _ vector: Vector) {
		let stride = plane == 0 ? current.yStride : current.cStride
		// Between fields of different polarity the zero vector points half a line away (Figure 112).
		let shift = vector.opposite ? (header.parity == 0 ? -2 : 2) : 0
		let region = VC1Region(x: x, y: y, width: size, height: size, mvX: vector.v.0, mvY: vector.v.1 + shift)
		let parity = vector.opposite ? header.parity ^ 1 : header.parity
		current.withPlane(plane) { interpolate(plane, region, from: frame, into: $0 + y * stride + x, stride: stride, parity: parity) }
	}

	private func compensateMacroblock(mbX: Int, mbY: Int, from frame: VC1Frame, _ vectors: [Vector], _ chroma: Vector) {
		if vectors.count == 4 {
			for i in 0..<4 { compensateField(0, x: mbX * 16 + 8 * (i & 1), y: mbY * 16 + 8 * (i >> 1), size: 8, from: frame, vectors[i]) }
		} else {
			compensateField(0, x: mbX * 16, y: mbY * 16, size: 16, from: frame, vectors[0])
		}
		for plane in 1...2 { compensateField(plane, x: mbX * 8, y: mbY * 8, size: 8, from: frame, chroma) }
	}

	private func compensateBidirectional(mbX: Int, mbY: Int, forward: [Vector], backward: [Vector]) {
		guard let later = reference else { return }
		if !forward.isEmpty { compensateMacroblock(mbX: mbX, mbY: mbY, from: source, forward, chromaVector(forward)) }
		if backward.isEmpty { return }
		if forward.isEmpty {
			compensateMacroblock(mbX: mbX, mbY: mbY, from: later, backward, chromaVector(backward))
			return
		}
		let saved = (0..<3).map { copyPart($0, mbX: mbX, mbY: mbY, field: false, part: 0) }
		compensateMacroblock(mbX: mbX, mbY: mbY, from: later, backward, chromaVector(backward))
		for plane in 0..<3 { averagePart(plane, mbX: mbX, mbY: mbY, field: false, part: 0, with: saved[plane]) }
	}
}
