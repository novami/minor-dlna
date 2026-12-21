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

/// Interlaced frame B pictures (SMPTE ST 421, 10.8): macroblocks with one frame or two field vectors per direction, or direct mode.
nonisolated extension VC1Decoder {
	private enum Direction { case forward, backward, interpolated, direct }

	private struct Motion {
		var field: Bool
		var direction: Direction
		/// MVSW: the bottom field is predicted from the other anchor than the top field.
		var switched = false
		var forward = [(Int, Int)](repeating: (0, 0), count: 2)
		var backward = [(Int, Int)](repeating: (0, 0), count: 2)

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
				storeContext(mbX: mbX, mbY: mbY, forward: [(0, 0), (0, 0)], backward: [(0, 0), (0, 0)])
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
		try decodeInterBlocks(mbX: mbX, mbY: mbY, mquant: mquant, coded: (0..<6).map { (cbp >> (5 - $0)) & 1 == 1 })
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
	private func directVectors(mbX: Int, mbY: Int, field: Bool) -> ([(Int, Int)], [(Int, Int)]) {
		var forward = [(Int, Int)](), backward = [(Int, Int)]()
		for part in 0..<2 {
			let i = (mbY * 2 + (field ? part : 0)) * lumaW + mbX * 2
			let v = reference.map { (Int($0.motionX[i]), Int($0.motionY[i])) } ?? (0, 0)
			forward.append(((v.0 * scaleFactor + 128) >> 8, (v.1 * scaleFactor + 128) >> 8))
			backward.append(((v.0 * (scaleFactor - 256) + 128) >> 8, (v.1 * (scaleFactor - 256) + 128) >> 8))
		}
		return (forward, backward)
	}

	/// The differentials in the order of the bits of 2MVBP or 4MVBP, added to the predictors of each direction.
	private func readVectors(_ motion: inout Motion, mbX: Int, mbY: Int, skipped: Bool, mvPresent: Bool) throws {
		let parts = motion.field ? 2 : 1
		var slots: [(part: Int, forward: Bool)] = []
		for part in 0..<parts {
			for isForward in [true, false] where motion.uses(forward: isForward, part: part) { slots.append((part, isForward)) }
		}
		var pattern = 0
		if !skipped {
			if slots.count == 4 {
				guard let p = Self.fourBlockPattern[header.fourMVBPTable].read(&bits) else { throw VC1Error.corrupt }
				pattern = p
			} else if slots.count == 2 {
				guard let p = Self.twoBlockPattern[header.twoMVBPTable].read(&bits) else { throw VC1Error.corrupt }
				pattern = p
			} else {
				pattern = mvPresent ? 1 : 0
			}
		}
		for (n, slot) in slots.enumerated() {
			let data = (pattern >> (slots.count - 1 - n)) & 1 == 1 ? try readInterlaceMotionData() : VC1MotionData()
			let context = slot.forward ? contextForward : contextBackward
			let predictor = interlacePredictor(mbX: mbX, mbY: mbY, field: motion.field, block: slot.part * 2, from: context)
			let v = wrapVector(predictor, data)
			if slot.forward { motion.forward[slot.part] = v } else { motion.backward[slot.part] = v }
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
		var filled = (0..<2).map { interlacePredictor(mbX: mbX, mbY: mbY, field: true, block: $0 * 2, from: context) }
		if !motion.field { filled[1] = filled[0] }
		if usedForward { motion.backward = filled } else { motion.forward = filled }
	}

	private func storeContext(mbX: Int, mbY: Int, forward: [(Int, Int)], backward: [(Int, Int)]) {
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
			var saved: [[UInt8]] = []
			for isForward in [true, false] where motion.uses(forward: isForward, part: part) {
				source = isForward ? past : future
				let v = isForward ? motion.forward[part] : motion.backward[part]
				predictPart(mbX: mbX, mbY: mbY, field: field, part: part, v)
				if motion.uses(forward: !isForward, part: part) && isForward {
					saved = (0..<3).map { copyPart($0, mbX: mbX, mbY: mbY, field: field, part: part) }
				}
			}
			if !saved.isEmpty {
				for plane in 0..<3 { averagePart(plane, mbX: mbX, mbY: mbY, field: field, part: part, with: saved[plane]) }
			}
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

	private func partOffsets(_ plane: Int, mbX: Int, mbY: Int, field: Bool, part: Int) -> [Int] {
		let size = plane == 0 ? 16 : 8
		let rowBytes = plane == 0 ? current.yStride : current.cStride
		let lines = stride(from: mbY * size + (field ? part : 0), to: (mbY + 1) * size, by: field ? 2 : 1)
		return lines.flatMap { line in (0..<size).map { line * rowBytes + mbX * size + $0 } }
	}

	private func copyPart(_ plane: Int, mbX: Int, mbY: Int, field: Bool, part: Int) -> [UInt8] {
		let offsets = partOffsets(plane, mbX: mbX, mbY: mbY, field: field, part: part)
		var copy: [UInt8] = []
		current.withPlane(plane) { pixels in copy = offsets.map { pixels[$0] } }
		return copy
	}

	private func averagePart(_ plane: Int, mbX: Int, mbY: Int, field: Bool, part: Int, with other: [UInt8]) {
		let offsets = partOffsets(plane, mbX: mbX, mbY: mbY, field: field, part: part)
		current.withPlane(plane) { pixels in
			for (n, o) in offsets.enumerated() { pixels[o] = UInt8((Int(pixels[o]) + Int(other[n]) + 1) >> 1) }
		}
	}
}
