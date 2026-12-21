import Foundation

/// Motion data of one field, kept with an anchor frame for the direct mode of later B fields.
nonisolated struct VC1FieldMotion {
	/// Quarter sample vectors per luma block.
	var x: [Int16]
	var y: [Int16]
	/// The vector refers to the field of the other polarity.
	var opposite: [Bool]
	var intra: [Bool]
	/// Per macroblock: coded with four vectors.
	var fourVectors: [Bool]

	init(blocks: Int = 0, macroblocks: Int = 0) {
		x = [Int16](repeating: 0, count: blocks)
		y = x
		opposite = [Bool](repeating: false, count: blocks)
		intra = [Bool](repeating: true, count: blocks)
		fourVectors = [Bool](repeating: false, count: macroblocks)
	}

	mutating func set(_ i: Int, _ v: (Int, Int), opposite isOpposite: Bool) {
		x[i] = Int16(truncatingIfNeeded: v.0)
		y[i] = Int16(truncatingIfNeeded: v.1)
		opposite[i] = isOpposite
		intra[i] = false
	}
}

/// The two field pictures of an interlaced frame (SMPTE ST 421, 10.1 to 10.4): each field is decoded on its own and woven into the frame.
nonisolated extension VC1Decoder {
	private static let fieldTypes: [(VC1PictureHeader.Kind, VC1PictureHeader.Kind)] = [
		(.intra, .intra), (.intra, .predicted), (.predicted, .intra), (.predicted, .predicted),
		(.bidirectional, .bidirectional), (.bidirectional, .biIntra), (.biIntra, .bidirectional), (.biIntra, .biIntra),
	]

	/// `bits` stands after FCM, `second` is the data of the field start code unit.
	func decodeFieldPictures(_ seq: VC1Sequence, second: VC1Bits?) throws -> [VC1Frame] {
		guard let second else { throw VC1Error.corrupt }
		let types = Self.fieldTypes[bits.read(3)]
		let isAnchor = types.0 == .intra || types.0 == .predicted
		try parseFieldFrameFields(seq, anchor: isAnchor)
		let frameHeader = header
		let rows = (seq.height / 2 + 15) / 16
		let woven = VC1Frame(mbWidth: seq.mbWidth, mbHeight: rows * 2, width: seq.width, height: seq.height)
		woven.interlaced = true
		woven.referenceDistance = frameHeader.referenceDistance
		woven.rangeMapY = seq.rangeMapY
		woven.rangeMapUV = seq.rangeMapUV
		// The references of the fields: the earlier anchor, whose fields intensity compensation changes as the fields ask.
		var past = isAnchor ? reference : previousAnchor
		var compensated = false
		for index in 0..<2 {
			header = frameHeader
			header.kind = index == 0 ? types.0 : types.1
			header.secondField = index == 1
			header.parity = (frameHeader.topFieldFirst ? 0 : 1) ^ index
			if index == 1 { bits = second }
			try parseFieldHeader(seq, rows: rows)
			prepare(seq, rows: rows)
			if header.kind == .predicted || header.kind == .bidirectional {
				// The P field of an opening I/P pair refers only to the first field, there is no earlier anchor.
				guard let base = past ?? (index == 1 ? VC1Frame(mbWidth: woven.mbWidth, mbHeight: woven.mbHeight, width: woven.width, height: woven.height) : nil) else {
					throw VC1Error.corrupt
				}
				if header.fieldIntensity.contains(where: { $0 != nil }) {
					// The first field of this frame is compensated only in the copy the second field predicts from.
					let composite = index == 1 ? overlay(base, field: woven, parity: header.parity ^ 1) : base.copy()
					compensate(composite, header.fieldIntensity)
					let kept = base.copy()
					compensate(kept, header.fieldIntensity.enumerated().map { index == 1 && $0.offset != header.parity ? nil : $0.element })
					past = kept
					compensated = true
					source = composite
				} else {
					source = index == 1 ? overlay(base, field: woven, parity: header.parity ^ 1) : base
				}
			}
			switch header.kind {
			case .intra, .biIntra: try decodeIntraPicture(seq)
			case .predicted: try decodePredictedField(seq)
			default: try decodeBidirectionalField(seq)
			}
			finishPicture(seq)
			weave(current, into: woven, parity: header.parity)
			if isAnchor { woven.fields[header.parity] = header.kind == .predicted ? contextFields.0 : VC1FieldMotion(blocks: lumaW * mbH * 2, macroblocks: mbW * mbH) }
		}
		current = woven
		if !isAnchor { return [woven.shown()] }
		if compensated { remappedReference = past }
		return anchor(woven)
	}

	/// The frame layer of a field picture pair (Table 85).
	private func parseFieldFrameFields(_ seq: VC1Sequence, anchor: Bool) throws {
		if seq.frameCounter { bits.skip(8) }
		var windows = seq.progressiveSegmented ? 1 : 2
		if seq.pullDown {
			if seq.progressiveSegmented {
				windows = 1 + bits.read(2)
			} else {
				header.topFieldFirst = bits.flag()
				windows = 2 + bits.read(1)
			}
		}
		if seq.panScan && bits.flag() { bits.skip(64 * windows) }
		header.rounding = bits.read(1)
		bits.skip(1)
		if anchor {
			if seq.referenceDistance {
				var distance = bits.read(2)
				if distance == 3 { while distance < 16 && bits.flag() { distance += 1 } }
				header.referenceDistance = distance
			}
		} else {
			guard let f = VC1Syntax.fraction(&bits) else { throw VC1Error.corrupt }
			(header.fractionNumerator, header.fractionDenominator) = f
		}
	}

	/// The layer of one field (Tables 87 to 89).
	private func parseFieldHeader(_ seq: VC1Sequence, rows: Int) throws {
		parseQuantizer(seq)
		if seq.postProcessing { bits.skip(2) }
		let columns = seq.mbWidth
		switch header.kind {
		case .intra, .biIntra:
			try parseIntraFields(seq, columns: columns, rows: rows)
			return
		case .predicted:
			header.twoReferences = bits.flag()
			if !header.twoReferences { header.sameReference = bits.flag() }
		default:
			header.twoReferences = true
		}
		try parseMotionHeader(seq)
		if seq.extendedDMV { throw VC1Error.unsupported("extended differential vectors") }
		var (mode, intensity) = VC1Syntax.mvMode(&bits, pquant: header.pquant, second: header.kind == .bidirectional)
		if intensity {
			(mode, _) = VC1Syntax.mvMode(&bits, pquant: header.pquant, second: true)
			// INTCOMPFIELD: 1 both fields, 00 top, 01 bottom.
			let fields = bits.flag() ? [0, 1] : [bits.read(1)]
			for field in fields { header.fieldIntensity[field] = (bits.read(6), bits.read(6)) }
		}
		header.motion = mode
		if header.kind == .bidirectional {
			if let plane = try VC1Bitplane.decode(&bits, columns: columns, rows: rows) { header.forwardBlocks = plane }
		}
		header.mbModeTable = bits.read(3)
		header.mvTable = bits.read(header.twoReferences ? 3 : 2)
		header.cbpTable = bits.read(3)
		if mode == .mixed { header.fourMVBPTable = bits.read(2) }
		parseDeltaQuantizer(seq)
		if seq.vstransform {
			header.transformFrame = bits.flag()
			if header.transformFrame { header.transformType = bits.read(2) }
		}
		header.acIndexChroma = bits.code012()
		header.dcTable = bits.read(1)
	}

	// MARK: Field planes

	/// A copy of the frame with the lines of one parity taken from another frame.
	private func overlay(_ frame: VC1Frame, field other: VC1Frame, parity: Int) -> VC1Frame {
		let out = frame.copy()
		for plane in 0..<3 {
			let stride = plane == 0 ? out.yStride : out.cStride
			let lines = out.mbHeight * (plane == 0 ? 16 : 8)
			other.withPlane(plane) { from in
				out.withPlane(plane) { to in
					for line in Swift.stride(from: parity, to: lines, by: 2) { (to + line * stride).update(from: from + line * stride, count: stride) }
				}
			}
		}
		return out
	}

	private func weave(_ field: VC1Frame, into frame: VC1Frame, parity: Int) {
		for plane in 0..<3 {
			let stride = plane == 0 ? field.yStride : field.cStride
			let lines = field.mbHeight * (plane == 0 ? 16 : 8)
			field.withPlane(plane) { from in
				frame.withPlane(plane) { to in
					for line in 0..<lines { (to + (2 * line + parity) * stride).update(from: from + line * stride, count: stride) }
				}
			}
		}
	}

	private func compensate(_ frame: VC1Frame, _ parameters: [(scale: Int, shift: Int)?]) {
		for parity in 0..<2 {
			guard let p = parameters[parity] else { continue }
			let (luma, chroma) = intensityTables(p)
			for plane in 0..<3 {
				let table = plane == 0 ? luma : chroma
				let stride = plane == 0 ? frame.yStride : frame.cStride
				let lines = frame.mbHeight * (plane == 0 ? 16 : 8)
				frame.withPlane(plane) { pixels in
					for line in Swift.stride(from: parity, to: lines, by: 2) {
						for i in 0..<stride { pixels[line * stride + i] = table[Int(pixels[line * stride + i])] }
					}
				}
			}
		}
	}
}
