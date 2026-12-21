import Foundation

private nonisolated let pquantTable = [0, 1, 2, 3, 4, 5, 6, 7, 8, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 27, 29, 31]

nonisolated extension VC1Decoder {
	/// Decodes one coded picture and returns the pictures that are ready to show, in display order.
	func decodePicture(_ input: VC1Bits, simple: Bool, size: Int) throws -> [VC1Frame] {
		guard let seq = sequence else { throw VC1Error.corrupt }
		bits = input
		if let reason = unsupportedReason { throw VC1Error.unsupported(reason) }
		header = VC1PictureHeader()
		if simple && size <= 1 {
			header.kind = .skipped
		} else if simple {
			try parseSimpleHeader(seq)
		} else {
			try parseAdvancedHeader(seq)
		}
		if header.fieldPair { return try decodeFieldPictures(seq, second: secondField) }
		if header.kind == .skipped {
			// A skipped picture repeats the reference without motion.
			guard let reference else { throw VC1Error.corrupt }
			let copy = reference.copy()
			copy.motionX = [Int16](repeating: 0, count: copy.motionX.count)
			copy.motionY = copy.motionX
			copy.intra = [Bool](repeating: false, count: copy.intra.count)
			copy.fields = [nil, nil]
			copy.rangeMapY = seq.rangeMapY
			copy.rangeMapUV = seq.rangeMapUV
			return anchor(copy)
		}
		prepare(seq)
		current.interlaced = header.frameInterlace
		current.rangeMapY = seq.rangeMapY
		current.rangeMapUV = seq.rangeMapUV
		switch header.kind {
		case .intra, .biIntra: try decodeIntraPicture(seq)
		case .bidirectional: if header.frameInterlace { try decodeInterlaceBidirectionalPicture(seq) } else { try decodeBidirectionalPicture(seq) }
		default: if header.frameInterlace { try decodeInterlaceFramePicture(seq) } else { try decodePredictedPicture(seq) }
		}
		finishPicture(seq)
		if header.kind == .intra || header.kind == .predicted { return anchor(current) }
		return [current.shown()]
	}

	/// Makes the picture the newest reference. With B pictures the previous anchor is shown now, the new one when the next anchor comes.
	func anchor(_ frame: VC1Frame) -> [VC1Frame] {
		previousAnchor = remappedReference ?? reference
		remappedReference = nil
		reference = frame
		guard let seq = sequence, seq.profile == .advanced || seq.maxBFrames > 0 else { return [frame.shown()] }
		defer { held = frame }
		return held.map { [$0.shown()] } ?? []
	}

	func parseQuantizer(_ seq: VC1Sequence) {
		header.pqIndex = bits.read(5)
		header.pquant = VC1Syntax.quantizer(seq.quantizer == 0 ? pquantTable[header.pqIndex] : header.pqIndex)
		header.halfQP = header.pqIndex <= 8 && bits.flag()
		switch seq.quantizer {
		case 0: header.uniform = header.pqIndex <= 8
		case 1: header.uniform = bits.flag()
		case 2: header.uniform = false
		default: header.uniform = true
		}
	}

	func parseDeltaQuantizer(_ seq: VC1Sequence) {
		guard seq.dquant != 0 else { return }
		if seq.dquant == 2 {
			header.dquantFrame = true
			header.dqProfile = 0
			let diff = bits.read(3)
			header.altPQuant = VC1Syntax.quantizer(diff == 7 ? bits.read(5) : header.pquant + diff + 1)
			return
		}
		header.dquantFrame = bits.flag()
		guard header.dquantFrame else { return }
		header.dqProfile = bits.read(2)
		switch header.dqProfile {
		case 1, 2: header.dqEdge = bits.read(2)
		case 3: header.dqBilevel = bits.flag()
		default: break
		}
		if !(header.dqProfile == 3 && !header.dqBilevel) {
			let diff = bits.read(3)
			header.altPQuant = VC1Syntax.quantizer(diff == 7 ? bits.read(5) : header.pquant + diff + 1)
		}
	}

	func parseMotionHeader(_ seq: VC1Sequence) throws {
		guard seq.extendedMV else { return }
		while header.mvRange < 3 && bits.flag() { header.mvRange += 1 }
	}

	/// MVMODE and the fields that follow it up to the coding set indices of a P picture.
	private func parsePredictedFields(_ seq: VC1Sequence, columns: Int, rows: Int) throws {
		var (mode, intensity) = VC1Syntax.mvMode(&bits, pquant: header.pquant, second: false)
		if intensity {
			(mode, _) = VC1Syntax.mvMode(&bits, pquant: header.pquant, second: true)
			header.intensity = (bits.read(6), bits.read(6))
		}
		header.motion = mode
		if mode == .mixed, let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) {
			header.mvType = plane
		} else if mode == .mixed {
			header.mvTypeRaw = true
		}
		if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.skip = plane } else { header.skipRaw = true }
		header.mvTable = bits.read(2)
		header.cbpTable = bits.read(2)
		parseDeltaQuantizer(seq)
		if seq.vstransform {
			header.transformFrame = bits.flag()
			if header.transformFrame { header.transformType = bits.read(2) }
		}
		header.acIndexChroma = bits.code012()
		header.dcTable = bits.read(1)
	}

	private func parseSimpleHeader(_ seq: VC1Sequence) throws {
		if seq.frameInterpolation { bits.skip(1) }
		bits.skip(2)
		if seq.rangeReduction { header.rangeReductionFrame = bits.flag() }
		if seq.maxBFrames == 0 {
			header.kind = bits.flag() ? .predicted : .intra
		} else {
			// PTYPE: 1 P, 01 I, 00 B or BI.
			switch bits.read(1) == 1 ? 2 : bits.read(1) {
			case 2: header.kind = .predicted
			case 1: header.kind = .intra
			default:
				header.kind = .bidirectional
				if let f = VC1Syntax.fraction(&bits) { (header.fractionNumerator, header.fractionDenominator) = f } else { header.kind = .biIntra }
			}
		}
		if header.kind == .intra || header.kind == .biIntra { bits.skip(7) }
		parseQuantizer(seq)
		try parseMotionHeader(seq)
		if seq.multires && (header.kind == .intra || header.kind == .predicted) { header.multiresIndex = bits.read(2) }
		let columns = seq.mbWidth
		let rows = seq.mbHeight
		switch header.kind {
		case .intra, .biIntra:
			header.acIndexChroma = bits.code012()
			header.acIndexLuma = bits.code012()
			header.dcTable = bits.read(1)
			lastRounding = 1
			header.rounding = 1
		case .predicted:
			try parsePredictedFields(seq, columns: columns, rows: rows)
			lastRounding ^= 1
			header.rounding = lastRounding
		default:
			try parseBidirectionalFields(seq, columns: columns, rows: rows)
			header.rounding = lastRounding
		}
	}

	private func parseAdvancedHeader(_ seq: VC1Sequence) throws {
		if seq.interlace, bits.flag() {
			if bits.flag() {
				header.fieldPair = true
				return
			}
			header.frameInterlace = true
		}
		var ptype = 0
		while ptype < 4 && bits.flag() { ptype += 1 }
		switch ptype {
		case 0: header.kind = .predicted
		case 1: header.kind = .bidirectional
		case 2: header.kind = .intra
		case 3: header.kind = .biIntra
		default: header.kind = .skipped
		}
		if seq.frameCounter { bits.skip(8) }
		var windows = seq.interlace && !seq.progressiveSegmented ? 2 : 1
		if seq.pullDown {
			if seq.interlace && !seq.progressiveSegmented {
				header.topFieldFirst = bits.flag()
				windows = 2 + bits.read(1)
			} else {
				windows = 1 + bits.read(2)
			}
		}
		if seq.panScan && bits.flag() { bits.skip(64 * windows) }
		if header.kind == .skipped { return }
		header.rounding = bits.read(1)
		if seq.interlace { bits.skip(1) }
		if seq.frameInterpolation { bits.skip(1) }
		// Interlaced frame B pictures carry BFRACTION after the quantizer.
		if header.kind == .bidirectional && !header.frameInterlace { parseFraction() }
		parseQuantizer(seq)
		if seq.postProcessing { bits.skip(2) }
		if header.kind == .bidirectional && header.frameInterlace { parseFraction() }
		let columns = seq.mbWidth
		let rows = seq.mbHeight
		if header.kind == .intra || header.kind == .biIntra {
			if header.frameInterlace {
				if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.fieldTx = plane } else { header.fieldTxRaw = true }
			}
			try parseIntraFields(seq, columns: columns, rows: rows)
		} else if header.kind == .bidirectional && header.frameInterlace {
			try parseMotionHeader(seq)
			try parseInterlaceFrameBidirectionalFields(seq, columns: columns, rows: rows)
		} else if header.kind == .bidirectional {
			try parseMotionHeader(seq)
			try parseBidirectionalFields(seq, columns: columns, rows: rows)
		} else if header.frameInterlace {
			try parseMotionHeader(seq)
			try parseInterlaceFrameFields(seq, columns: columns, rows: rows)
		} else {
			try parseMotionHeader(seq)
			try parsePredictedFields(seq, columns: columns, rows: rows)
		}
	}

	/// ACPRED to VOPDQUANT of an advanced profile I or BI picture or field.
	func parseIntraFields(_ seq: VC1Sequence, columns: Int, rows: Int) throws {
		if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.acPred = plane } else { header.acPredRaw = true }
		if seq.overlap && header.pquant <= 8 {
			header.overlapMode = bits.code012()
			if header.overlapMode == 2 {
				if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.overFlags = plane } else { header.overFlagsRaw = true }
			}
		}
		header.acIndexChroma = bits.code012()
		header.acIndexLuma = bits.code012()
		header.dcTable = bits.read(1)
		parseDeltaQuantizer(seq)
	}

	private func parseFraction() {
		if let f = VC1Syntax.fraction(&bits) { (header.fractionNumerator, header.fractionDenominator) = f }
	}

	/// The fields of an interlaced frame B picture after MVRANGE (Table 84).
	private func parseInterlaceFrameBidirectionalFields(_ seq: VC1Sequence, columns: Int, rows: Int) throws {
		if seq.extendedDMV { throw VC1Error.unsupported("extended differential vectors") }
		if bits.flag() { throw VC1Error.corrupt }
		if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.direct = plane } else { header.directRaw = true }
		if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.skip = plane } else { header.skipRaw = true }
		header.mbModeTable = bits.read(2)
		header.mvTable = bits.read(2)
		header.cbpTable = bits.read(3)
		header.twoMVBPTable = bits.read(2)
		header.fourMVBPTable = bits.read(2)
		parseInterlaceFrameTail(seq)
	}

	/// VOPDQUANT, the transform type and the coding set indices that end the header of interlaced frame P and B pictures.
	private func parseInterlaceFrameTail(_ seq: VC1Sequence) {
		parseDeltaQuantizer(seq)
		if seq.vstransform {
			header.transformFrame = bits.flag()
			if header.transformFrame { header.transformType = bits.read(2) }
		}
		header.acIndexChroma = bits.code012()
		header.dcTable = bits.read(1)
	}

	/// The fields of an interlaced frame P picture after the quantizer and MVRANGE (Table 83).
	private func parseInterlaceFrameFields(_ seq: VC1Sequence, columns: Int, rows: Int) throws {
		if seq.extendedDMV { throw VC1Error.unsupported("extended differential vectors") }
		header.fourMVSwitch = bits.flag()
		if bits.flag() { header.intensity = (bits.read(6), bits.read(6)) }
		if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.skip = plane } else { header.skipRaw = true }
		header.mbModeTable = bits.read(2)
		header.mvTable = bits.read(2)
		header.cbpTable = bits.read(3)
		header.twoMVBPTable = bits.read(2)
		if header.fourMVSwitch { header.fourMVBPTable = bits.read(2) }
		parseInterlaceFrameTail(seq)
	}

	/// The fields of a B picture after the quantizer: MVMODE is one bit, then the direct and skip bitplanes.
	private func parseBidirectionalFields(_ seq: VC1Sequence, columns: Int, rows: Int) throws {
		header.motion = bits.flag() ? .quarter : .halfPelBilinear
		if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.direct = plane } else { header.directRaw = true }
		if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.skip = plane } else { header.skipRaw = true }
		header.mvTable = bits.read(2)
		header.cbpTable = bits.read(2)
		parseDeltaQuantizer(seq)
		if seq.vstransform {
			header.transformFrame = bits.flag()
			if header.transformFrame { header.transformType = bits.read(2) }
		}
		header.acIndexChroma = bits.code012()
		header.dcTable = bits.read(1)
	}
}
