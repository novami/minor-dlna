import Foundation

/// A motion vector per luma block, used as the prediction context of one direction of an interlaced B picture.
nonisolated struct VC1Vectors {
	var x: [Int16]
	var y: [Int16]

	init(count: Int = 0) {
		x = [Int16](repeating: 0, count: count)
		y = x
	}
}

/// Up to four vectors of a macroblock, kept off the heap: it is filled once per macroblock.
nonisolated struct VC1Quad {
	private var first: (Int, Int), second: (Int, Int), third: (Int, Int), fourth: (Int, Int)

	init(repeating v: (Int, Int) = (0, 0)) {
		(first, second, third, fourth) = (v, v, v, v)
	}

	subscript(i: Int) -> (Int, Int) {
		get { i == 0 ? first : (i == 1 ? second : (i == 2 ? third : fourth)) }
		set {
			switch i {
			case 0: first = newValue
			case 1: second = newValue
			case 2: third = newValue
			default: fourth = newValue
			}
		}
	}
}

/// Interlaced frame B pictures (SMPTE ST 421, 10.8): macroblocks with one frame or two field vectors per direction, or direct mode.
nonisolated extension VC1Decoder {
	private enum Direction { case forward, backward, interpolated, direct }

	private struct Motion {
		var field: Bool
		var direction: Direction
		/// MVSW: the bottom field is predicted from the other anchor than the top field.
		var switched = false
		var forward = VC1Quad()
		var backward = VC1Quad()

		func uses(forward isForward: Bool, part: Int) -> Bool {
			switch direction {
			case .interpolated, .direct: return true
			case .forward: return isForward != (switched && part == 1)
			case .backward: return isForward == (switched && part == 1)
			}
		}
	}

	func decodeInterlaceBidirectionalPicture(_ seq: VC1Sequence) throws {
		guard previousAnchor != nil, reference != nil else { throw VC1Error.corrupt }
		contextForward = VC1Vectors(count: mbW * mbH * 4)
		contextBackward = contextForward
		scaleFactor = bidirectionalScale()
		for mbY in 0..<mbH {
			for mbX in 0..<mbW {
				try decodeInterlaceBidirectionalMacroblock(mbX: mbX, mbY: mbY)
				if bits.overrun { throw VC1Error.corrupt }
			}
		}
	}

	private func decodeInterlaceBidirectionalMacroblock(mbX: Int, mbY: Int) throws {
		let index = mbY * mbW + mbX
		for i in 0..<4 { setInter(bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1)) }
		let skipped = header.skip?[index] ?? bits.flag()
		var kind = 0
		var mvPresent = false
		var transform = 2
		if !skipped {
			guard let symbol = Self.frameModes[header.mbModeTable].read(&bits) else { throw VC1Error.corrupt }
			let row = VC1InterlaceTables.frameRows[symbol]
			if row.type == 4 {
				try decodeInterlaceIntra(mbX: mbX, mbY: mbY)
				storeContext(mbX: mbX, mbY: mbY, forward: VC1Quad(), backward: VC1Quad())
				return
			}
			(kind, mvPresent, transform) = (row.type, row.mvPresent == 1, row.transform)
		}
		mbKind[index] = UInt8(kind)
		var motion = Motion(field: kind == 1, direction: .direct)
		if !(header.direct?[index] ?? bits.flag()) { motion.direction = readDirection() }
		if motion.field && (motion.direction == .forward || motion.direction == .backward) && !skipped { motion.switched = bits.flag() }
		var cbp = 0
		if !skipped && transform != 2 { cbp = try readInterlaceCBP() }
		fieldTxMB[index] = !skipped && (transform == 1 || (transform == 2 && kind == 1))
		if motion.direction == .direct {
			(motion.forward, motion.backward) = directVectors(mbX: mbX, mbY: mbY, field: motion.field)
		} else {
			try readVectors(&motion, mbX: mbX, mbY: mbY, skipped: skipped, mvPresent: mvPresent)
		}
		storeContext(mbX: mbX, mbY: mbY, forward: motion.forward, backward: motion.backward)
		predict(motion, mbX: mbX, mbY: mbY)
		guard cbp != 0 else { return }
		let mquant = macroblockQuantizer(x: mbX, y: mbY)
		try decodeInterBlocks(mbX: mbX, mbY: mbY, mquant: mquant, coded: Self.codedPatterns[cbp])
	}

	/// BMVTYPE: the shorter code means the anchor that is nearer according to BFRACTION.
	private func readDirection() -> Direction {
		let nearBackward = header.fractionNumerator * 2 >= header.fractionDenominator
		if !bits.flag() { return nearBackward ? .backward : .forward }
		if bits.flag() { return .interpolated }
		return nearBackward ? .forward : .backward
	}

	// MARK: Vectors

	/// The vectors of direct mode from the two vectors of the co-located macroblock of the later anchor (10.8.6.6).
	private func directVectors(mbX: Int, mbY: Int, field: Bool) -> (VC1Quad, VC1Quad) {
		var forward = VC1Quad(), backward = VC1Quad()
		for part in 0..<2 {
			let i = (mbY * 2 + (field ? part : 0)) * lumaW + mbX * 2
			let v = reference.map { (Int($0.motionX[i]), Int($0.motionY[i])) } ?? (0, 0)
			forward[part] = ((v.0 * scaleFactor + 128) >> 8, (v.1 * scaleFactor + 128) >> 8)
			backward[part] = ((v.0 * (scaleFactor - 256) + 128) >> 8, (v.1 * (scaleFactor - 256) + 128) >> 8)
		}
		return (forward, backward)
	}

	/// The differentials in the order of the bits of 2MVBP or 4MVBP, added to the predictors of each direction.
	private func readVectors(_ motion: inout Motion, mbX: Int, mbY: Int, skipped: Bool, mvPresent: Bool) throws {
		let parts = motion.field ? 2 : 1
		var count = 0
		for slot in 0..<parts * 2 where motion.uses(forward: slot & 1 == 0, part: slot >> 1) { count += 1 }
		var pattern = 0
		if !skipped {
			if count == 4 {
				guard let p = Self.fourBlockPattern[header.fourMVBPTable].read(&bits) else { throw VC1Error.corrupt }
				pattern = p
			} else if count == 2 {
				guard let p = Self.twoBlockPattern[header.twoMVBPTable].read(&bits) else { throw VC1Error.corrupt }
				pattern = p
			} else {
				pattern = mvPresent ? 1 : 0
			}
		}
		var n = 0
		for slot in 0..<parts * 2 {
			let part = slot >> 1, isForward = slot & 1 == 0
			guard motion.uses(forward: isForward, part: part) else { continue }
			let data = (pattern >> (count - 1 - n)) & 1 == 1 ? try readInterlaceMotionData() : VC1MotionData()
			n += 1
			let context = isForward ? contextForward : contextBackward
			let predictor = interlacePredictor(mbX: mbX, mbY: mbY, field: motion.field, block: part * 2, from: context)
			let v = wrapVector(predictor, data)
			if isForward { motion.forward[part] = v } else { motion.backward[part] = v }
		}
		if !motion.field {
			motion.forward[1] = motion.forward[0]
			motion.backward[1] = motion.backward[0]
		}
		fillHoles(&motion, mbX: mbX, mbY: mbY)
	}

	/// The context entries of a direction the macroblock does not use are filled with its predictors (10.8.6.7.1).
	private func fillHoles(_ motion: inout Motion, mbX: Int, mbY: Int) {
		guard motion.direction == .forward || motion.direction == .backward else { return }
		let usedForward = motion.direction == .forward
		if motion.switched {
			// Each context takes the vector of the field that used it for both fields.
			let forwardPart = usedForward ? 0 : 1
			motion.forward[1 - forwardPart] = motion.forward[forwardPart]
			motion.backward[forwardPart] = motion.backward[1 - forwardPart]
			return
		}
		let context = usedForward ? contextBackward : contextForward
		var filled = VC1Quad()
		for part in 0..<2 { filled[part] = interlacePredictor(mbX: mbX, mbY: mbY, field: true, block: part * 2, from: context) }
		if !motion.field { filled[1] = filled[0] }
		if usedForward { motion.backward = filled } else { motion.forward = filled }
	}

	private func storeContext(mbX: Int, mbY: Int, forward: VC1Quad, backward: VC1Quad) {
		for block in 0..<4 {
			let i = (mbY * 2 + (block >> 1)) * lumaW + mbX * 2 + (block & 1)
			contextForward.x[i] = Int16(truncatingIfNeeded: forward[block >> 1].0)
			contextForward.y[i] = Int16(truncatingIfNeeded: forward[block >> 1].1)
			contextBackward.x[i] = Int16(truncatingIfNeeded: backward[block >> 1].0)
			contextBackward.y[i] = Int16(truncatingIfNeeded: backward[block >> 1].1)
		}
	}

	private func setInter(bx: Int, by: Int) {
		let i = by * lumaW + bx
		current.intra[i] = false
		blockIntra[i] = false
	}

	// MARK: Motion compensation

	private func predict(_ motion: Motion, mbX: Int, mbY: Int) {
		guard let past = previousAnchor, let future = reference else { return }
		let field = motion.field
		for part in 0..<(field ? 2 : 1) {
			let both = motion.uses(forward: true, part: part) && motion.uses(forward: false, part: part)
			for isForward in [true, false] where motion.uses(forward: isForward, part: part) {
				source = isForward ? past : future
				predictPart(mbX: mbX, mbY: mbY, field: field, part: part, isForward ? motion.forward[part] : motion.backward[part])
				if both && isForward { savePart(mbX: mbX, mbY: mbY, field: field, part: part) }
			}
			if both { averagePart(mbX: mbX, mbY: mbY, field: field, part: part) }
		}
	}

	/// The frame macroblock, or the lines of one of its fields.
	private func predictPart(mbX: Int, mbY: Int, field: Bool, part: Int, _ v: (Int, Int)) {
		if field {
			fieldPredict(0, x: mbX * 16, y: mbY * 16 + part, width: 16, rows: 8, v)
			let c = chromaFieldVector(v)
			for plane in 1...2 { fieldPredict(plane, x: mbX * 8, y: mbY * 8 + part, width: 8, rows: 4, c) }
		} else {
			framePredict(0, x: mbX * 16, y: mbY * 16, size: 16, v)
			let c = chromaFrameVector(v)
			for plane in 1...2 { framePredict(plane, x: mbX * 8, y: mbY * 8, size: 8, c) }
		}
	}

	/// Runs `body` with every line of the macroblock (or of one of its fields) in the three planes and its place in `savedPart`.
	private func eachLine(mbX: Int, mbY: Int, field: Bool, part: Int, _ body: (_ line: UnsafeMutablePointer<UInt8>, _ saved: Int, _ size: Int) -> Void) {
		var saved = 0
		for plane in 0..<3 {
			let size = plane == 0 ? 16 : 8
			let rowBytes = plane == 0 ? current.yStride : current.cStride
			current.withPlane(plane) { pixels in
				for line in stride(from: mbY * size + (field ? part : 0), to: (mbY + 1) * size, by: field ? 2 : 1) {
					body(pixels + line * rowBytes + mbX * size, saved, size)
					saved += size
				}
			}
		}
	}

	func savePart(mbX: Int, mbY: Int, field: Bool, part: Int) {
		savedPart.withUnsafeMutableBufferPointer { buffer in
			guard let base = buffer.baseAddress else { return }
			eachLine(mbX: mbX, mbY: mbY, field: field, part: part) { memcpy(base + $1, $0, $2) }
		}
	}

	/// Averages the prediction in the picture with the saved one, rounding up.
	func averagePart(mbX: Int, mbY: Int, field: Bool, part: Int) {
		savedPart.withUnsafeBufferPointer { buffer in
			guard let base = buffer.baseAddress else { return }
			eachLine(mbX: mbX, mbY: mbY, field: field, part: part) { line, saved, size in
				for c in stride(from: 0, to: size, by: 8) {
					let at = UnsafeMutableRawPointer(line + c)
					let a = at.loadUnaligned(as: SIMD8<UInt8>.self)
					let b = UnsafeRawPointer(base + saved + c).loadUnaligned(as: SIMD8<UInt8>.self)
					at.storeBytes(of: (a | b) &- ((a ^ b) &>> 1), as: SIMD8<UInt8>.self)
				}
			}
		}
	}
}
