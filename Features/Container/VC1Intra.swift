import Foundation

/// Where in the picture a block sits: plane 0 luma, 1 and 2 color difference, in blocks.
nonisolated struct VC1BlockPosition {
	var plane: Int
	var x: Int
	var y: Int
}

nonisolated extension VC1Decoder {
	/// Sets up the frame and the block state for the picture whose header was just read.
	func prepare(_ seq: VC1Sequence, rows: Int? = nil) {
		mbW = seq.mbWidth
		mbH = rows ?? seq.mbHeight
		lumaW = mbW * 2
		chromaBase = lumaW * mbH * 2
		chromaCount = mbW * mbH
		let total = chromaBase + 2 * chromaCount
		current = VC1Frame(mbWidth: mbW, mbHeight: mbH, width: seq.width, height: seq.height)
		dcQ = [Int32](repeating: 0, count: total)
		acRow = [Int16](repeating: 0, count: total * 7)
		acColumn = [Int16](repeating: 0, count: total * 7)
		blockIntra = [Bool](repeating: false, count: total)
		stepDC = [Int16](repeating: 1, count: total)
		stepAC = [Int16](repeating: 1, count: total)
		codedBlock = [Bool](repeating: false, count: total)
		blockQuad = [UInt8](repeating: 0, count: total)
		blockType = [UInt8](repeating: 0, count: total)
		chromaMotionX = [Int16](repeating: 0, count: chromaCount)
		chromaMotionY = [Int16](repeating: 0, count: chromaCount)
		firstMode3 = true
		alternateQuantizer = false
		overlapFlags = [Bool](repeating: true, count: mbW * mbH)
		fieldTxMB = [Bool](repeating: false, count: mbW * mbH)
		mbKind = [UInt8](repeating: 255, count: mbW * mbH)
		let intraPicture = header.kind == .intra || header.kind == .biIntra
		let onSmoothing = seq.overlap && (header.pquant >= 9 || (seq.profile == .advanced && intraPicture && header.overlapMode != 0))
		overlapActive = onSmoothing && header.kind != .bidirectional
		simpleDirection = seq.profile != .advanced && intraPicture
		if !simpleDirection {
			defaultPredictor = false
			intraOffset = 128
		} else {
			defaultPredictor = !(seq.overlap && header.pquant >= 9)
			intraOffset = defaultPredictor ? 0 : 128
		}
		if overlapActive {
			overlapPlane = [[Int16](repeating: 0, count: mbW * mbH * 256), [Int16](repeating: 0, count: mbW * mbH * 64),
				[Int16](repeating: 0, count: mbW * mbH * 64)]
			intraBlockMap = [Bool](repeating: false, count: total)
		}
	}

	func blockIndex(_ p: VC1BlockPosition) -> Int {
		switch p.plane {
		case 0: return p.y * lumaW + p.x
		case 1: return chromaBase + p.y * mbW + p.x
		default: return chromaBase + chromaCount + p.y * mbW + p.x
		}
	}

	// MARK: Quantizer

	/// MQUANT of the macroblock at (x, y) from the picture level signalling, without a per macroblock difference.
	func edgeQuantizer(x: Int, y: Int) -> Int {
		guard header.dquantFrame else { return header.pquant }
		let left = x == 0, top = y == 0, right = x == mbW - 1, bottom = y == mbH - 1
		let alt: Bool
		switch header.dqProfile {
		case 0: alt = left || top || right || bottom
		case 1:
			switch header.dqEdge {
			case 0: alt = left || top
			case 1: alt = top || right
			case 2: alt = right || bottom
			default: alt = bottom || left
			}
		case 2:
			switch header.dqEdge {
			case 0: alt = left
			case 1: alt = top
			case 2: alt = right
			default: alt = bottom
			}
		default: alt = false
		}
		alternateQuantizer = alt
		return alt ? header.altPQuant : header.pquant
	}

	/// MQUANT after the optional MQDIFF of the macroblock layer.
	func macroblockQuantizer(x: Int, y: Int) -> Int {
		guard header.dquantFrame, header.dqProfile == 3 else { return edgeQuantizer(x: x, y: y) }
		if header.dqBilevel {
			alternateQuantizer = bits.flag()
			return alternateQuantizer ? header.altPQuant : header.pquant
		}
		let diff = bits.read(3)
		return VC1Syntax.quantizer(diff == 7 ? bits.read(5) : header.pquant + diff)
	}

	func dcStepSize(_ mquant: Int) -> Int { mquant <= 2 ? 2 * mquant : (mquant <= 4 ? 8 : mquant / 2 + 6) }

	func doubleQuant(_ mquant: Int) -> Int { 2 * mquant + (mquant == header.pquant && header.halfQP && !alternateQuantizer ? 1 : 0) }

	// MARK: Intra pictures

	func decodeIntraPicture(_ seq: VC1Sequence) throws {
		for mbY in 0..<mbH {
			for mbX in 0..<mbW {
				let index = mbY * mbW + mbX
				if header.frameInterlace { fieldTxMB[index] = header.fieldTx?[index] ?? bits.flag() }
				let cbp = try intraCodedBlockPattern(mbX: mbX, mbY: mbY)
				let acPred = seq.profile == .advanced ? (header.acPred?[index] ?? bits.flag()) : bits.flag()
				if seq.profile == .advanced && header.overlapMode == 2 { overlapFlags[index] = header.overFlags?[index] ?? bits.flag() }
				let mquant = macroblockQuantizer(x: mbX, y: mbY)
				try decodeIntraMacroblock(mbX: mbX, mbY: mbY, mquant: mquant, cbp: cbp, acPred: acPred, inPicture: false)
			}
			if bits.overrun { throw VC1Error.corrupt }
		}
	}

	func intraCodedBlockPattern(mbX: Int, mbY: Int) throws -> Int {
		guard let decoded = Self.cbpIntra.read(&bits) else { throw VC1Error.corrupt }
		func coded(_ dx: Int, _ dy: Int) -> Int {
			let x = mbX * 2 + dx, y = mbY * 2 + dy
			return x < 0 || y < 0 ? 0 : (codedBlock[y * lumaW + x] ? 1 : 0)
		}
		let l1 = coded(-1, 0), l3 = coded(-1, 1), t2 = coded(0, -1), t3 = coded(1, -1), lt3 = coded(-1, -1)
		var y0 = lt3 == t2 ? l1 : t2
		y0 ^= (decoded >> 5) & 1
		var y1 = t2 == t3 ? y0 : t3
		y1 ^= (decoded >> 4) & 1
		var y2 = l1 == y0 ? l3 : y0
		y2 ^= (decoded >> 3) & 1
		var y3 = y0 == y1 ? y2 : y1
		y3 ^= (decoded >> 2) & 1
		return y0 << 5 | y1 << 4 | y2 << 3 | y3 << 2 | (decoded & 3)
	}

	func decodeIntraMacroblock(mbX: Int, mbY: Int, mquant: Int, cbp: Int, acPred: Bool, inPicture: Bool) throws {
		for b in 0..<6 {
			let position: VC1BlockPosition
			if b < 4 {
				position = VC1BlockPosition(plane: 0, x: mbX * 2 + (b & 1), y: mbY * 2 + (b >> 1))
			} else {
				position = VC1BlockPosition(plane: b - 3, x: mbX, y: mbY)
			}
			let coded = (cbp >> (5 - b)) & 1 == 1
			if b < 4 { codedBlock[blockIndex(position)] = coded }
			try decodeIntraBlock(position, mquant: mquant, coded: coded, acPred: acPred, inPicture: inPicture)
		}
	}
}
