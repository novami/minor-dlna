import Foundation

/// Interlaced frame P pictures (SMPTE ST 421, 10.7): macroblocks with one frame vector, two field vectors, four frame or four field vectors.
nonisolated extension VC1Decoder {
	static let frameModes = VC1InterlaceTables.frameMBMode.map { VC1VLC($0) }
	static let frameFourModes = VC1InterlaceTables.frameFourMVMBMode.map { VC1VLC($0) }
	static let interlaceCBP = VC1InterlaceTables.cbpcy.map { VC1VLC($0) }
	static let fourBlockPattern = VC1InterlaceTables.fourMVBlockPattern.map { VC1VLC($0) }
	static let twoBlockPattern = VC1InterlaceTables.twoMVBlockPattern.map { VC1VLC($0) }
	static let oneReferenceVectors = VC1InterlaceTables.oneReferenceMV.map { VC1VLC($0) }

	private static let offsetTable = [0, 1, 2, 4, 8, 16, 32, 64, 128]
	private static let roundTable = [0, 0, 0, 1]
	private static let roundTableField = [0, 0, 1, 2, 4, 4, 5, 6, 2, 2, 3, 8, 6, 6, 7, 12]

	func decodeInterlaceFramePicture(_ seq: VC1Sequence) throws {
		guard let ref = reference else { throw VC1Error.corrupt }
		source = header.intensity == nil ? ref : intensityCompensated(ref)
		remappedReference = header.intensity == nil ? nil : source
		for mbY in 0..<mbH {
			for mbX in 0..<mbW {
				try decodeInterlaceFrameMacroblock(mbX: mbX, mbY: mbY)
				if bits.overrun { throw VC1Error.corrupt }
			}
		}
	}

	// MARK: Macroblock layer (Table 91)

	private func decodeInterlaceFrameMacroblock(mbX: Int, mbY: Int) throws {
		let index = mbY * mbW + mbX
		if header.skip?[index] ?? bits.flag() {
			let v = interlacePredictor(mbX: mbX, mbY: mbY, field: false, block: 0)
			mbKind[index] = 0
			storeVectors(mbX: mbX, mbY: mbY, VC1Quad(repeating: v))
			predictInterlaced(mbX: mbX, mbY: mbY, kind: 0, vectors: VC1Quad(repeating: v))
			return
		}
		let modes = header.fourMVSwitch ? Self.frameFourModes[header.mbModeTable] : Self.frameModes[header.mbModeTable]
		guard let symbol = modes.read(&bits) else { throw VC1Error.corrupt }
		let row = (header.fourMVSwitch ? VC1InterlaceTables.frameFourMVRows : VC1InterlaceTables.frameRows)[symbol]
		if row.type == 4 { try decodeInterlaceIntra(mbX: mbX, mbY: mbY); return }
		mbKind[index] = UInt8(row.type)
		var cbp = 0
		if row.transform != 2 { cbp = try readInterlaceCBP() }
		fieldTxMB[index] = row.transform == 1 || (row.transform == 2 && (row.type == 1 || row.type == 3))
		var vectors = VC1Quad()
		switch row.type {
		case 0:
			let data = row.mvPresent == 1 ? try readInterlaceMotionData() : VC1MotionData()
			let v = wrapVector(interlacePredictor(mbX: mbX, mbY: mbY, field: false, block: 0), data)
			vectors = VC1Quad(repeating: v)
			storeVectors(mbX: mbX, mbY: mbY, vectors)
		case 1:
			guard let pattern = Self.twoBlockPattern[header.twoMVBPTable].read(&bits) else { throw VC1Error.corrupt }
			for p in 0..<2 {
				let data = (pattern >> (1 - p)) & 1 == 1 ? try readInterlaceMotionData() : VC1MotionData()
				let v = wrapVector(interlacePredictor(mbX: mbX, mbY: mbY, field: true, block: p * 2), data)
				vectors[p * 2] = v
				vectors[p * 2 + 1] = v
				storeVector(bx: mbX * 2, by: mbY * 2 + p, v)
				storeVector(bx: mbX * 2 + 1, by: mbY * 2 + p, v)
			}
		default:
			guard let pattern = Self.fourBlockPattern[header.fourMVBPTable].read(&bits) else { throw VC1Error.corrupt }
			for i in 0..<4 {
				let data = (pattern >> (3 - i)) & 1 == 1 ? try readInterlaceMotionData() : VC1MotionData()
				vectors[i] = wrapVector(interlacePredictor(mbX: mbX, mbY: mbY, field: row.type == 3, block: i), data)
				storeVector(bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1), vectors[i])
			}
		}
		predictInterlaced(mbX: mbX, mbY: mbY, kind: row.type, vectors: vectors)
		guard cbp != 0 else { return }
		let mquant = macroblockQuantizer(x: mbX, y: mbY)
		try decodeInterBlocks(mbX: mbX, mbY: mbY, mquant: mquant, coded: Self.codedPatterns[cbp])
	}

	func decodeInterlaceIntra(mbX: Int, mbY: Int) throws {
		let index = mbY * mbW + mbX
		mbKind[index] = 4
		fieldTxMB[index] = bits.flag()
		var cbp = 0
		if bits.flag() { cbp = try readInterlaceCBP() }
		let acPred = bits.flag()
		let mquant = macroblockQuantizer(x: mbX, y: mbY)
		for i in 0..<4 { storeIntraBlockMark(bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1)) }
		try decodeIntraMacroblock(mbX: mbX, mbY: mbY, mquant: mquant, cbp: cbp, acPred: acPred, inPicture: true)
	}

	func readInterlaceCBP() throws -> Int {
		guard let index = Self.interlaceCBP[header.cbpTable].read(&bits) else { throw VC1Error.corrupt }
		return index + 1
	}

	/// MVDATA of interlaced pictures with one reference (Figure 113), without extended differential ranges.
	func readInterlaceMotionData() throws -> VC1MotionData {
		guard let index = Self.oneReferenceVectors[header.mvTable].read(&bits) else { throw VC1Error.corrupt }
		var data = VC1MotionData()
		if index == 71 {
			let (kx, ky) = Self.longBits[header.mvRange]
			data.dx = bits.read(kx)
			data.dy = bits.read(ky)
			return data
		}
		func component(_ i: Int) -> Int {
			guard i != 0 else { return 0 }
			let val = bits.read(i)
			let sign = -(val & 1)
			return (sign ^ ((val >> 1) + Self.offsetTable[i])) - sign
		}
		data.dx = component((index + 1) % 9)
		data.dy = component((index + 1) / 9)
		return data
	}

	private func storeVectors(mbX: Int, mbY: Int, _ v: VC1Quad) {
		for i in 0..<4 { storeVector(bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1), v[i]) }
	}

	// MARK: Motion vector prediction (10.7.3.5)

	/// The predictor of the vector of block `block` (column + 2 * row) of the macroblock. For field vectors the row is the field.
	func interlacePredictor(mbX: Int, mbY: Int, field: Bool, block: Int, from context: VC1Vectors? = nil) -> (Int, Int) {
		let column = block & 1
		let parity = block >> 1
		func vector(_ mx: Int, _ my: Int, _ blk: Int) -> (Int, Int) {
			let i = (my * 2 + (blk >> 1)) * lumaW + mx * 2 + (blk & 1)
			if let context { return (Int(context.x[i]), Int(context.y[i])) }
			return (Int(current.motionX[i]), Int(current.motionY[i]))
		}
		/// The candidate from a neighbouring macroblock: `side` is the block column that touches the current block.
		func neighbour(_ mx: Int, _ my: Int, side: Int, left: Bool) -> (Int, Int)? {
			guard mx >= 0, mx < mbW, my >= 0 else { return nil }
			let kind = mbKind[my * mbW + mx]
			guard kind != 255, kind != 4 else { return nil }
			let fieldMB = kind == 1 || kind == 3
			if field { return vector(mx, my, side + 2 * (fieldMB || left ? parity : 1)) }
			if fieldMB {
				let a = vector(mx, my, side), b = vector(mx, my, side + 2)
				return ((a.0 + b.0 + 1) >> 1, (a.1 + b.1 + 1) >> 1)
			}
			return vector(mx, my, side + 2 * (left ? parity : 1))
		}
		let a = neighbour(mbX - 1, mbY, side: 1, left: true)
		let b = neighbour(mbX, mbY - 1, side: column, left: false)
		let c = mbX < mbW - 1 ? neighbour(mbX + 1, mbY - 1, side: 0, left: false) : neighbour(mbX - 1, mbY - 1, side: 1, left: false)
		let candidates: ((Int, Int)?, (Int, Int)?, (Int, Int)?)
		switch block {
		case 0: candidates = (a, b, c)
		case 1: candidates = (vector(mbX, mbY, 0), b, c)
		case 2: candidates = field ? (a, b, c) : (a, vector(mbX, mbY, 0), vector(mbX, mbY, 1))
		default: candidates = field ? (vector(mbX, mbY, 2), b, c) : (vector(mbX, mbY, 2), vector(mbX, mbY, 0), vector(mbX, mbY, 1))
		}
		var valid = VC1Quad()
		var count = 0
		for candidate in [candidates.0, candidates.1, candidates.2] {
			guard let candidate else { continue }
			valid[count] = candidate
			count += 1
		}
		return field ? fieldPredictor(valid, count) : framePredictor(valid, count)
	}

	private func median(_ a: Int, _ b: Int, _ c: Int) -> Int { max(min(a, b), min(max(a, b), c)) }

	/// Figure 145.
	private func framePredictor(_ v: VC1Quad, _ count: Int) -> (Int, Int) {
		switch count {
		case 0: return (0, 0)
		case 1: return v[0]
		default:
			// A missing third vector is zero.
			return (median(v[0].0, v[1].0, v[2].0), median(v[0].1, v[1].1, v[2].1))
		}
	}

	/// Figure 147: vectors that point to the same field as the block are preferred over those to the opposite field.
	private func fieldPredictor(_ v: VC1Quad, _ count: Int) -> (Int, Int) {
		if count < 2 { return v[0] }
		var same = 0, firstSame = -1, firstOpposite = -1
		for i in 0..<count {
			if v[i].1 & 4 == 0 {
				same += 1
				if firstSame < 0 { firstSame = i }
			} else if firstOpposite < 0 {
				firstOpposite = i
			}
		}
		if count == 3 && (same == 3 || same == 0) { return (median(v[0].0, v[1].0, v[2].0), median(v[0].1, v[1].1, v[2].1)) }
		return v[same >= count - same ? firstSame : firstOpposite]
	}

	// MARK: Motion compensation (10.7.4.1)

	func chromaFrameVector(_ v: (Int, Int)) -> (Int, Int) {
		((v.0 + Self.roundTable[v.0 & 3]) >> 1, (v.1 + Self.roundTable[v.1 & 3]) >> 1)
	}

	func chromaFieldVector(_ v: (Int, Int)) -> (Int, Int) {
		((v.0 + Self.roundTable[v.0 & 3]) >> 1, (v.1 >> 4) * 8 + Self.roundTableField[v.1 & 15])
	}

	private func predictInterlaced(mbX: Int, mbY: Int, kind: Int, vectors: VC1Quad) {
		let x0 = mbX * 16, y0 = mbY * 16, cx0 = mbX * 8, cy0 = mbY * 8
		switch kind {
		case 0:
			framePredict(0, x: x0, y: y0, size: 16, vectors[0])
			let c = chromaFrameVector(vectors[0])
			for plane in 1...2 { framePredict(plane, x: cx0, y: cy0, size: 8, c) }
		case 1:
			for p in 0..<2 {
				fieldPredict(0, x: x0, y: y0 + p, width: 16, rows: 8, vectors[p * 2])
				let c = chromaFieldVector(vectors[p * 2])
				for plane in 1...2 { fieldPredict(plane, x: cx0, y: cy0 + p, width: 8, rows: 4, c) }
			}
		case 2:
			for i in 0..<4 {
				let col = i & 1, row = i >> 1
				framePredict(0, x: x0 + 8 * col, y: y0 + 8 * row, size: 8, vectors[i])
				let c = chromaFrameVector(vectors[i])
				for plane in 1...2 { framePredict(plane, x: cx0 + 4 * col, y: cy0 + 4 * row, size: 4, c) }
			}
		default:
			for i in 0..<4 {
				let col = i & 1, p = i >> 1
				fieldPredict(0, x: x0 + 8 * col, y: y0 + p, width: 8, rows: 8, vectors[i])
				let c = chromaFieldVector(vectors[i])
				for plane in 1...2 { fieldPredict(plane, x: cx0 + 4 * col, y: cy0 + p, width: 4, rows: 4, c) }
			}
		}
	}

	func framePredict(_ plane: Int, x: Int, y: Int, size: Int, _ v: (Int, Int)) {
		let stride = plane == 0 ? current.yStride : current.cStride
		let region = VC1Region(x: x, y: y, width: size, height: size, mvX: v.0, mvY: v.1)
		current.withPlane(plane) { interpolate(plane, region, from: source, into: $0 + y * stride + x, stride: stride) }
	}

	/// Predicts `rows` lines of one field starting at frame line `y`: the field the vector points to follows the parity of its start line.
	func fieldPredict(_ plane: Int, x: Int, y: Int, width: Int, rows: Int, _ v: (Int, Int)) {
		let stride = plane == 0 ? current.yStride : current.cStride
		let line = y + (v.1 >> 2)
		let region = VC1Region(x: x, y: line >> 1, width: width, height: rows, mvX: v.0, mvY: v.1 & 3)
		current.withPlane(plane) { interpolate(plane, region, from: source, into: $0 + y * stride + x, stride: 2 * stride, parity: line & 1) }
	}
}
