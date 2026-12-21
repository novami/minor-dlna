import Foundation

nonisolated extension VC1Decoder {
	func decodePredictedPicture(_ seq: VC1Sequence) throws {
		guard let ref = reference else { throw VC1Error.corrupt }
		if seq.extendedDMV { throw VC1Error.unsupported("extended differential vectors") }
		source = header.intensity == nil ? ref : intensityCompensated(ref)
		// B pictures that follow use the remapped reference as their earlier anchor.
		remappedReference = header.intensity == nil ? nil : source
		for mbY in 0..<mbH {
			for mbX in 0..<mbW {
				try decodePredictedMacroblock(mbX: mbX, mbY: mbY, seq)
				if bits.overrun { throw VC1Error.corrupt }
			}
		}
	}

	/// The reference with the luma and color difference samples remapped as the picture header asks (8.3.8).
	func intensityCompensated(_ ref: VC1Frame) -> VC1Frame {
		guard let parameters = header.intensity else { return ref }
		let (lutY, lutC) = intensityTables(parameters)
		let out = ref.copy()
		out.y = ref.y.map { lutY[Int($0)] }
		out.u = ref.u.map { lutC[Int($0)] }
		out.v = ref.v.map { lutC[Int($0)] }
		return out
	}

	/// The luma and color difference remapping of LUMSCALE and LUMSHIFT.
	func intensityTables(_ parameters: (scale: Int, shift: Int)) -> ([UInt8], [UInt8]) {
		let (lumaScale, lumaShift) = parameters
		var scale: Int, shift: Int
		if lumaScale == 0 {
			scale = -64
			shift = 255 * 64 - lumaShift * 2 * 64
			if lumaShift > 31 { shift += 128 * 64 }
		} else {
			scale = lumaScale + 32
			shift = lumaShift > 31 ? lumaShift * 64 - 64 * 64 : lumaShift * 64
		}
		let lutY = (0..<256).map { UInt8(max(0, min(255, (scale * $0 + shift + 32) >> 6))) }
		let lutC = (0..<256).map { UInt8(max(0, min(255, (scale * ($0 - 128) + 128 * 64 + 32) >> 6))) }
		return (lutY, lutC)
	}

	// MARK: Macroblocks

	func decodePredictedMacroblock(mbX: Int, mbY: Int, _ seq: VC1Sequence) throws {
		let index = mbY * mbW + mbX
		let fourMV = header.motion == .mixed ? (header.mvType?[index] ?? bits.flag()) : false
		let skipped = header.skip?[index] ?? bits.flag()
		if fourMV {
			try decodeFourVectors(mbX: mbX, mbY: mbY, skipped: skipped)
		} else {
			try decodeOneVector(mbX: mbX, mbY: mbY, skipped: skipped)
		}
	}

	func setMacroblockIntra(mbX: Int, mbY: Int, chroma: Bool) {
		blockIntra[chromaBase + mbY * mbW + mbX] = chroma
		blockIntra[chromaBase + chromaCount + mbY * mbW + mbX] = chroma
	}

	private func decodeOneVector(mbX: Int, mbY: Int, skipped: Bool) throws {
		let bx = mbX * 2, by = mbY * 2
		if skipped {
			let v = predictedVector(bx: bx, by: by, whole: true)
			setWholeVector(bx, by, v)
			setMacroblockIntra(mbX: mbX, mbY: mbY, chroma: false)
			predictWhole(mbX: mbX, mbY: mbY, v)
			return
		}
		let data = try readMotionData()
		if data.intra {
			for i in 0..<4 { storeIntraBlockMark(bx: bx + (i & 1), by: by + (i >> 1)) }
			setMacroblockIntra(mbX: mbX, mbY: mbY, chroma: true)
			var acPred = false
			var cbp = 0
			var mquant = 0
			if data.more {
				acPred = bits.flag()
				cbp = try readPredictedPattern()
				mquant = macroblockQuantizer(x: mbX, y: mbY)
			} else {
				mquant = macroblockQuantizer(x: mbX, y: mbY)
				acPred = bits.flag()
			}
			try decodeIntraMacroblock(mbX: mbX, mbY: mbY, mquant: mquant, cbp: cbp, acPred: acPred, inPicture: true)
			return
		}
		let v = wrapVector(predictedVector(bx: bx, by: by, whole: true), data)
		setWholeVector(bx, by, v)
		setMacroblockIntra(mbX: mbX, mbY: mbY, chroma: false)
		predictWhole(mbX: mbX, mbY: mbY, v)
		guard data.more else { return }
		let cbp = try readPredictedPattern()
		let mquant = macroblockQuantizer(x: mbX, y: mbY)
		try decodeInterBlocks(mbX: mbX, mbY: mbY, mquant: mquant, coded: (0..<6).map { (cbp >> (5 - $0)) & 1 == 1 })
	}

	private func setWholeVector(_ bx: Int, _ by: Int, _ v: (Int, Int)) {
		for i in 0..<4 { storeVector(bx: bx + (i & 1), by: by + (i >> 1), v) }
	}

	private func readPredictedPattern() throws -> Int {
		guard let cbp = Self.cbpInter[header.cbpTable].read(&bits) else { throw VC1Error.corrupt }
		return cbp
	}

	private func decodeFourVectors(mbX: Int, mbY: Int, skipped: Bool) throws {
		let bx = mbX * 2, by = mbY * 2
		var cbp = 0
		if !skipped { cbp = try readPredictedPattern() }
		var intra = [Bool](repeating: false, count: 4)
		var more = [Bool](repeating: false, count: 4)
		var vectors = [(Int, Int)](repeating: (0, 0), count: 4)
		for i in 0..<4 {
			let x = bx + (i & 1), y = by + (i >> 1)
			var data = VC1MotionData()
			if !skipped && (cbp >> (5 - i)) & 1 == 1 { data = try readMotionData() }
			if data.intra {
				intra[i] = true
				storeIntraBlockMark(bx: x, by: y)
			} else {
				vectors[i] = wrapVector(predictedVector(bx: x, by: y, whole: false), data)
				storeVector(bx: x, by: y, vectors[i])
			}
			more[i] = data.more
		}
		let intraCount = intra.filter { $0 }.count
		let chromaIntra = intraCount >= 3
		setMacroblockIntra(mbX: mbX, mbY: mbY, chroma: chromaIntra)
		for i in 0..<4 where !intra[i] {
			let x = bx + (i & 1), y = by + (i >> 1)
			predictBlock(mbX: mbX, mbY: mbY, block: i, vectors[i], x: x * 8, y: y * 8)
		}
		if !chromaIntra { predictChroma(mbX: mbX, mbY: mbY, chromaVector(vectors, intra)) }
		if skipped { return }
		guard intraCount > 0 || more.contains(true) || cbp & 3 != 0 else { return }
		let mquant = macroblockQuantizer(x: mbX, y: mbY)
		var acPred = false
		if hasNonZeroPredictor(mbX: mbX, mbY: mbY, intra: intra, chromaIntra: chromaIntra) { acPred = bits.flag() }
		var coded = [Bool](repeating: false, count: 6)
		for i in 0..<4 { coded[i] = more[i] }
		coded[4] = cbp & 2 != 0
		coded[5] = cbp & 1 != 0
		if intraCount == 0 {
			try decodeInterBlocks(mbX: mbX, mbY: mbY, mquant: mquant, coded: coded)
			return
		}
		try decodeMixedBlocks(mbX: mbX, mbY: mbY, mquant: mquant, acPred: acPred, intra: intra, chromaIntra: chromaIntra, coded: coded)
	}

	/// Whether an intra block of this macroblock has an intra neighbour above or to the left (decides if ACPRED is sent).
	private func hasNonZeroPredictor(mbX: Int, mbY: Int, intra: [Bool], chromaIntra: Bool) -> Bool {
		for i in 0..<4 where intra[i] {
			let x = mbX * 2 + (i & 1), y = mbY * 2 + (i >> 1)
			if (y > 0 && blockIntra[(y - 1) * lumaW + x]) || (x > 0 && blockIntra[y * lumaW + x - 1]) { return true }
		}
		if chromaIntra {
			for p in 1...2 {
				let base = chromaBase + (p - 1) * chromaCount + mbY * mbW + mbX
				if (mbY > 0 && blockIntra[base - mbW]) || (mbX > 0 && blockIntra[base - 1]) { return true }
			}
		}
		return false
	}

	/// 4-MV macroblock with intra blocks: intra and inter blocks in the order Y0..Y3, Cb, Cr.
	private func decodeMixedBlocks(mbX: Int, mbY: Int, mquant: Int, acPred: Bool, intra: [Bool], chromaIntra: Bool, coded: [Bool]) throws {
		var transform = VC1MacroblockTransform()
		let interCoded = (0..<6).contains { coded[$0] && !(($0 < 4 ? intra[$0] : chromaIntra)) }
		if interCoded && seqUsesMacroblockTransform { transform.choice = try readMacroblockTransform() }
		for b in 0..<6 {
			let position = blockPosition(mbX: mbX, mbY: mbY, b)
			let isIntra = b < 4 ? intra[b] : chromaIntra
			if isIntra {
				try decodeIntraBlock(position, mquant: mquant, coded: coded[b], acPred: acPred, inPicture: true)
			} else if coded[b] {
				try decodeInterBlock(position, mquant: mquant, transform: &transform)
			}
		}
	}

	func blockPosition(mbX: Int, mbY: Int, _ b: Int) -> VC1BlockPosition {
		b < 4 ? VC1BlockPosition(plane: 0, x: mbX * 2 + (b & 1), y: mbY * 2 + (b >> 1)) : VC1BlockPosition(plane: b - 3, x: mbX, y: mbY)
	}

	/// The color difference vector of a 4-MV macroblock from the luma vectors of its inter blocks (Figure 57).
	private func chromaVector(_ v: [(Int, Int)], _ intra: [Bool]) -> (Int, Int) {
		let list = (0..<4).filter { !intra[$0] }.map { v[$0] }
		var ix = 0, iy = 0
		switch list.count {
		case 4:
			func median4(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Int { (a + b + c + d - max(a, b, c, d) - min(a, b, c, d)) / 2 }
			ix = median4(list[0].0, list[1].0, list[2].0, list[3].0)
			iy = median4(list[0].1, list[1].1, list[2].1, list[3].1)
		case 3:
			func median3(_ a: Int, _ b: Int, _ c: Int) -> Int { max(min(a, b), min(max(a, b), c)) }
			ix = median3(list[0].0, list[1].0, list[2].0)
			iy = median3(list[0].1, list[1].1, list[2].1)
		default:
			ix = (list[0].0 + list[1].0) / 2
			iy = (list[0].1 + list[1].1) / 2
		}
		return (ix, iy)
	}
}

/// The transform type state inside one macroblock.
nonisolated struct VC1MacroblockTransform {
	var choice: VC1Syntax.TransformChoice?
	var first = true
}
