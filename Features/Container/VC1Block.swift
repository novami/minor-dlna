import Foundation

nonisolated extension VC1Decoder {
	// MARK: Coding sets

	/// The index into `VC1Tables.coefficientSets` for a coding set index of the picture header.
	func codingSet(index: Int, intra: Bool) -> Int {
		let base: Int
		switch index {
		case 0: base = header.pqIndex <= 8 ? 6 : 2
		case 1: base = 0
		default: base = 4
		}
		return base + (intra ? 0 : 1)
	}

	/// The code size of the escape mode 3 levels, Table 59 when the quantizer may be small or vary, Table 60 otherwise.
	func escapeLevelSize() throws -> Int {
		if header.pquant <= 7 || header.dquantFrame {
			let v = bits.read(3)
			return v == 0 ? 8 + bits.read(2) : v
		}
		var zeros = 0
		while zeros < 6 && !bits.flag() { zeros += 1 }
		return 2 + zeros
	}

	/// Reads run, level and last of the coefficients of one (sub) block into `quantized`, a raster of `width` columns with a row stride of 8.
	func readCoefficients(set: Int, start: Int, scan: [UInt8], width: Int, count: Int) throws {
		let table = VC1Tables.coefficientSets[set]
		let vlc = Self.codedSets[set]
		let escape = table.run.count
		var position = start
		while true {
			guard let index = vlc.read(&bits) else { throw VC1Error.corrupt }
			var run = 0, level = 0, last = false
			if index != escape {
				run = Int(table.run[index])
				level = Int(table.level[index])
				last = table.last[index]
				if bits.flag() { level = -level }
			} else if let mode = escapeMode() {
				(run, level, last) = try escapedSymbol(table, vlc, mode: mode)
			} else {
				last = bits.flag()
				if firstMode3 {
					firstMode3 = false
					levelBits = try escapeLevelSize()
					runBits = 3 + bits.read(2)
				}
				run = bits.read(runBits)
				let negative = bits.flag()
				level = bits.read(levelBits)
				if negative { level = -level }
			}
			position += run
			guard position < count, !bits.overrun else { throw VC1Error.corrupt }
			let p = Int(scan[position])
			quantized[(p / width) * 8 + p % width] = Int32(level)
			position += 1
			if last { break }
		}
	}

	/// ESCMODE: 1 or 2, nil for the fixed length escape of mode 3.
	private func escapeMode() -> Int? {
		if bits.flag() { return 1 }
		return bits.flag() ? 2 : nil
	}

	private func escapedSymbol(_ table: VC1Tables.Coefficients, _ vlc: VC1VLC, mode: Int) throws -> (Int, Int, Bool) {
		guard let index = vlc.read(&bits), index < table.run.count else { throw VC1Error.corrupt }
		var run = Int(table.run[index])
		var level = Int(table.level[index])
		let last = table.last[index]
		let flag = last ? 1 : 0
		if mode == 1 {
			let deltas = table.deltaLevel[flag]
			guard run < deltas.count else { throw VC1Error.corrupt }
			level += Int(deltas[run])
		} else {
			let deltas = table.deltaRun[flag]
			guard level < deltas.count else { throw VC1Error.corrupt }
			run += Int(deltas[level]) + 1
		}
		if bits.flag() { level = -level }
		return (run, level, last)
	}

	func readDCDifference(luma: Bool, mquant: Int) throws -> Int {
		let vlc = (luma ? Self.intraLumaDC : Self.intraChromaDC)[header.dcTable]
		guard var d = vlc.read(&bits) else { throw VC1Error.corrupt }
		if d == 0 { return 0 }
		if d == 119 {
			d = bits.read(mquant == 1 ? 10 : (mquant == 2 ? 9 : 8))
		} else if mquant == 1 {
			d = d * 4 + bits.read(2) - 3
		} else if mquant == 2 {
			d = d * 2 + bits.read(1) - 1
		}
		return bits.flag() ? -d : d
	}

	// MARK: Intra blocks

	func scaled(_ value: Int32, from: Int16, to: Int16) -> Int32 {
		if from == to { return value }
		return Int32((Int(value) * Int(from) * Self.scaleTable[Int(to)] + 0x20000) >> 18)
	}

	/// Decodes one intra block and writes it to the picture (or to the overlap plane).
	func decodeIntraBlock(_ position: VC1BlockPosition, mquant: Int, coded: Bool, acPred: Bool, inPicture: Bool) throws {
		let idx = blockIndex(position)
		let width = position.plane == 0 ? lumaW : mbW
		let hasLeft = position.x > 0 && blockIntra[idx - 1]
		let hasTop = position.y > 0 && blockIntra[idx - width]
		let hasCorner = position.x > 0 && position.y > 0 && blockIntra[idx - width - 1]
		let dcStep = dcStepSize(mquant)
		let step = Int16(dcStep)
		let acStepValue = Int16(doubleQuant(mquant) - 1)

		// DC prediction.
		let defaultValue = Int32((1024 + dcStep / 2) / dcStep)
		let a: Int32? = hasTop ? scaled(dcQ[idx - width], from: stepDC[idx - width], to: step) : nil
		let b: Int32? = hasCorner ? scaled(dcQ[idx - width - 1], from: stepDC[idx - width - 1], to: step) : nil
		let c: Int32? = hasLeft ? scaled(dcQ[idx - 1], from: stepDC[idx - 1], to: step) : nil
		var left = true
		var predictor: Int32 = 0
		if simpleDirection {
			// Figure 39: an unavailable neighbour counts with the default value, which is 0 when overlap smoothing is on.
			let fill = defaultPredictor ? defaultValue : 0
			let av = a ?? fill, bv = b ?? fill, cv = c ?? fill
			if abs(Int(bv - av)) <= abs(Int(bv - cv)) { predictor = cv } else { left = false; predictor = av }
		} else if let av = a, let cv = c {
			if abs(Int((b ?? 0) - av)) <= abs(Int((b ?? 0) - cv)) { predictor = cv } else { left = false; predictor = av }
		} else if let av = a {
			left = false
			predictor = av
		} else if let cv = c {
			predictor = cv
		}

		for i in 0..<64 { quantized[i] = 0 }
		let luma = position.plane == 0
		let difference = try readDCDifference(luma: luma, mquant: mquant)
		let dc = predictor + Int32(difference)

		// AC coefficients.
		let intraPicture = header.kind == .intra || header.kind == .biIntra
		let usePrediction = acPred && (left ? hasLeft : hasTop)
		let scan: [UInt8]
		// Interlaced frame pictures pick the scan by whether the prediction is used (10.5.2), progressive intra pictures by ACPRED.
		if header.frameInterlace {
			scan = !usePrediction ? VC1Tables.interlace8x8 : (left ? VC1Tables.intraVertical : VC1Tables.intraHorizontal)
		} else if intraPicture {
			scan = !acPred ? VC1Tables.intraNormal : (left ? VC1Tables.intraVertical : VC1Tables.intraHorizontal)
		} else {
			scan = header.fieldPair ? VC1Tables.interlace8x8 : VC1Tables.inter8x8
		}
		if coded {
			let setIndex = luma ? (intraPicture ? header.acIndexLuma : header.acIndexChroma) : header.acIndexChroma
			let set = codingSet(index: setIndex, intra: luma)
			try readCoefficients(set: set, start: 1, scan: scan, width: 8, count: 64)
		}
		if usePrediction {
			if left {
				let n = (idx - 1) * 7
				for r in 1..<8 { quantized[r * 8] += scaled(Int32(acColumn[n + r - 1]), from: stepAC[idx - 1], to: acStepValue) }
			} else {
				let n = (idx - width) * 7
				for col in 1..<8 { quantized[col] += scaled(Int32(acRow[n + col - 1]), from: stepAC[idx - width], to: acStepValue) }
			}
		}
		quantized[0] = dc

		// Remember the quantized values for the prediction of later blocks.
		dcQ[idx] = dc
		stepDC[idx] = step
		stepAC[idx] = acStepValue
		blockIntra[idx] = true
		for i in 0..<7 {
			acRow[idx * 7 + i] = Int16(truncatingIfNeeded: quantized[i + 1])
			acColumn[idx * 7 + i] = Int16(truncatingIfNeeded: quantized[(i + 1) * 8])
		}

		// Inverse quantization and transform.
		let double = Int32(doubleQuant(mquant))
		let nonUniform = !header.uniform
		let scale = Int32(mquant)
		for i in 1..<64 where quantized[i] != 0 {
			let q = quantized[i]
			var v = q * double
			if nonUniform { v += q < 0 ? -scale : scale }
			quantized[i] = v
		}
		quantized[0] = dc * Int32(dcStep)
		workspace = quantized
		VC1Transform.inverse(&workspace, width: 8, height: 8)
		storeIntra(position)
	}

	func storeIntra(_ p: VC1BlockPosition) {
		let offset = Int32(overlapActive ? 0 : intraOffset)
		if overlapActive {
			let stride = p.plane == 0 ? current.yStride : current.cStride
			for r in 0..<8 {
				for c in 0..<8 { overlapPlane[p.plane][(p.y * 8 + r) * stride + p.x * 8 + c] = Int16(truncatingIfNeeded: workspace[r * 8 + c]) }
			}
			intraBlockMap[blockIndex(p)] = true
			return
		}
		switch p.plane {
		case 0: write(&current.y, stride: current.yStride, p, offset)
		case 1: write(&current.u, stride: current.cStride, p, offset)
		default: write(&current.v, stride: current.cStride, p, offset)
		}
	}

	private func write(_ plane: inout [UInt8], stride: Int, _ p: VC1BlockPosition, _ offset: Int32) {
		for r in 0..<8 {
			let row = destinationRow(p, r) * stride + p.x * 8
			for c in 0..<8 {
				let v = workspace[r * 8 + c] + offset
				plane[row + c] = UInt8(max(0, min(255, v)))
			}
		}
	}

	/// The picture row of row `r` of a block: luma blocks of a field transformed macroblock hold one field each.
	func destinationRow(_ p: VC1BlockPosition, _ r: Int) -> Int {
		if p.plane == 0 && header.frameInterlace && fieldTxMB[(p.y >> 1) * mbW + (p.x >> 1)] { return (p.y >> 1) * 16 + 2 * r + (p.y & 1) }
		return p.y * 8 + r
	}
}
