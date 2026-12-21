import Foundation

nonisolated extension MPEG4Decoder {
	// MARK: I and P macroblocks

	func decodeIPMacroblock(_ mx: Int, _ my: Int, quant: inout Int) throws {
		let w = layer.mbWidth
		let index = my * w + mx
		if header.type == 1, bits.flag() { // not coded
			state.quant[index] = quant
			state.intra[index] = false
			state.skipped[index] = true
			setVectors(index, 0, 0, all: true)
			resetIntraState(mx, my)
			predictInter(mx, my, mvs: [(0, 0), (0, 0), (0, 0), (0, 0)], fourVectors: false)
			return
		}
		var mbType = 0, cbpc = 0
		let table = header.type == 0 ? Self.mcbpcI : Self.mcbpcP
		while true {
			guard let row = table.read(&bits) else { throw Failure.invalid }
			if row == -1 { continue }
			mbType = table.value(row, 2)
			cbpc = table.value(row, 3)
			break
		}
		let intra = header.type == 0 || mbType >= 3
		let acPred = intra ? bits.flag() : false
		guard let cbpyRow = Self.cbpy.read(&bits) else { throw Failure.invalid }
		let cbp = Self.cbpy.value(cbpyRow, intra ? 2 : 3) << 2 | cbpc
		if mbType == 1 || mbType == 4 { quant = min(max(quant + [-1, -2, 1, 2][bits.read(2)], 1), 31) }
		state.quant[index] = quant
		state.intra[index] = intra
		if intra {
			setVectors(index, 0, 0, all: true)
			for b in 0..<6 { try decodeIntraBlock(b, mx, my, quant: quant, acPred: acPred, coded: (cbp >> (5 - b)) & 1 == 1) }
			return
		}
		resetIntraState(mx, my)
		var mvs: [(Int, Int)] = []
		let count = mbType == 2 ? 4 : 1
		for b in 0..<count {
			let (px, py) = predictVector(mx, my, block: b, forward: true)
			let x = try readVectorComponent(fcode: header.fcodeForward, pred: px)
			let y = try readVectorComponent(fcode: header.fcodeForward, pred: py)
			mvs.append((x, y))
			setVector(index, block: count == 4 ? b : -1, x, y)
		}
		if count == 1 { mvs = [mvs[0], mvs[0], mvs[0], mvs[0]] }
		predictInter(mx, my, mvs: mvs, fourVectors: count == 4)
		for b in 0..<6 where (cbp >> (5 - b)) & 1 == 1 { try decodeInterBlock(b, mx, my, quant: quant) }
	}

	// MARK: Intra blocks

	private func plane(_ b: Int) -> Int { b < 4 ? 0 : b - 3 }

	func resetIntraState(_ mx: Int, _ my: Int) {
		let w = layer.mbWidth
		let index = my * w + mx
		for k in 0..<4 { state.dcY[index * 4 + k] = 1024 }
		state.dcU[index] = 1024
		state.dcV[index] = 1024
		for k in 0..<(4 * 16) { state.acY[index * 64 + k] = 0 }
		for k in 0..<16 {
			state.acU[index * 16 + k] = 0
			state.acV[index * 16 + k] = 0
		}
	}

	private func decodeIntraBlock(_ b: Int, _ mx: Int, _ my: Int, quant q: Int, acPred: Bool, coded: Bool) throws {
		let w = layer.mbWidth
		let index = my * w + mx
		let p = plane(b)
		// Position of the block in the grid of its plane and of the blocks around it.
		let gridWidth = p == 0 ? 2 * w : w
		let bx = p == 0 ? 2 * mx + (b & 1) : mx, by = p == 0 ? 2 * my + (b >> 1) : my
		func owner(_ x: Int, _ y: Int) -> Int { p == 0 ? (y >> 1) * w + (x >> 1) : y * w + x }
		func available(_ x: Int, _ y: Int) -> Bool {
			guard x >= 0, y >= 0, x < gridWidth, y < (p == 0 ? 2 * layer.mbHeight : layer.mbHeight) else { return false }
			let o = owner(x, y)
			return o == index || state.packet[o] == state.packet[index]
		}
		func dcAt(_ x: Int, _ y: Int) -> Int32 {
			guard available(x, y) else { return 1024 }
			switch p {
			case 0: return state.dcY[(owner(x, y)) * 4 + (y & 1) * 2 + (x & 1)]
			case 1: return state.dcU[owner(x, y)]
			default: return state.dcV[owner(x, y)]
			}
		}
		let a = dcAt(bx - 1, by), bb = dcAt(bx - 1, by - 1), c = dcAt(bx, by - 1)
		let fromTop = abs(a - bb) < abs(bb - c)
		let predicted = fromTop ? c : a
		let scaler = Self.dcScaler(luma: p == 0, quant: q)
		// DC through its own code, or as the first coefficient when the picture says so.
		guard header.intraDCThreshold == 0 || q < 13 + 2 * (header.intraDCThreshold - 1) && header.intraDCThreshold < 7 else { throw Failure.unsupported }
		let sizeTable = p == 0 ? Self.dcLuma : Self.dcChroma
		guard let sizeRow = sizeTable.read(&bits) else { throw Failure.invalid }
		let size = sizeTable.value(sizeRow, 2)
		var diff = 0
		if size > 0 {
			diff = bits.read(size)
			if diff < 1 << (size - 1) { diff -= (1 << size) - 1 }
			if size > 8 { _ = bits.read(1) }
		}
		let level = (Int(predicted) + scaler / 2) / scaler + diff
		let dc = Int32(level * scaler)
		switch p {
		case 0: state.dcY[index * 4 + (b >> 1) * 2 + (b & 1)] = dc
		case 1: state.dcU[index] = dc
		default: state.dcV[index] = dc
		}
		var levels = [Int32](repeating: 0, count: 64)
		if coded {
			let scan = acPred ? (fromTop ? MPEG4Tables.alternateHorizontal : MPEG4Tables.alternateVertical) : MPEG4Tables.zigzag
			try readCoefficients(intra: true, start: 1, scan: scan, into: &levels)
		}
		// AC prediction from the neighbour the DC came from.
		let nx = fromTop ? bx : bx - 1, ny = fromTop ? by - 1 : by
		if acPred, available(nx, ny) {
			let neighbourQuant = state.quant[owner(nx, ny)]
			let base = acBase(p, owner(nx, ny), (ny & 1) * 2 + (nx & 1))
			for i in 1..<8 {
				let stored = Int(acValue(p, base + (fromTop ? 8 + i : i)))
				let v = neighbourQuant == q ? stored : (stored * neighbourQuant + (stored >= 0 ? q / 2 : -q / 2)) / q
				levels[fromTop ? i : i * 8] += Int32(v)
			}
		}
		let own = acBase(p, index, b & 3)
		for i in 1..<8 {
			setAC(p, own + i, Int16(truncatingIfNeeded: levels[i * 8]))
			setAC(p, own + 8 + i, Int16(truncatingIfNeeded: levels[i]))
		}
		levels[0] = dc
		dequantize(&levels, intra: true, quant: q)
		var pixels = [Int32](repeating: 0, count: 64)
		MPEG4Transform.idct(levels, into: &pixels)
		store(pixels, block: b, mx, my, add: false)
	}

	private func acBase(_ p: Int, _ mbIndex: Int, _ block: Int) -> Int { p == 0 ? (mbIndex * 4 + block) * 16 : mbIndex * 16 }

	private func acValue(_ p: Int, _ i: Int) -> Int16 { p == 0 ? state.acY[i] : p == 1 ? state.acU[i] : state.acV[i] }

	private func setAC(_ p: Int, _ i: Int, _ v: Int16) {
		switch p {
		case 0: state.acY[i] = v
		case 1: state.acU[i] = v
		default: state.acV[i] = v
		}
	}

	// MARK: Inter blocks

	private func decodeInterBlock(_ b: Int, _ mx: Int, _ my: Int, quant q: Int) throws {
		var levels = [Int32](repeating: 0, count: 64)
		try readCoefficients(intra: false, start: 0, scan: MPEG4Tables.zigzag, into: &levels)
		dequantize(&levels, intra: false, quant: q)
		var pixels = [Int32](repeating: 0, count: 64)
		MPEG4Transform.idct(levels, into: &pixels)
		store(pixels, block: b, mx, my, add: true)
	}

	/// Writes the 8x8 block into the picture, on top of the prediction when `add`.
	func store(_ pixels: [Int32], block b: Int, _ mx: Int, _ my: Int, add: Bool) {
		guard let pic = current else { return }
		let w = pic.width
		func put(_ plane: inout [UInt8], stride: Int, x0: Int, y0: Int) {
			for r in 0..<8 {
				for c in 0..<8 {
					let i = (y0 + r) * stride + x0 + c
					let v = (add ? Int32(plane[i]) : 0) + pixels[r * 8 + c]
					plane[i] = UInt8(min(max(v, 0), 255))
				}
			}
		}
		switch b {
		case 0..<4: put(&pic.y, stride: w, x0: mx * 16 + (b & 1) * 8, y0: my * 16 + (b >> 1) * 8)
		case 4: put(&pic.u, stride: w / 2, x0: mx * 8, y0: my * 8)
		default: put(&pic.v, stride: w / 2, x0: mx * 8, y0: my * 8)
		}
	}
}

nonisolated extension MPEG4Decoder {
	// MARK: B macroblocks

	func decodeBMacroblock(_ mx: Int, _ my: Int, quant: inout Int) throws {
		let index = my * layer.mbWidth + mx
		state.intra[index] = false
		state.quant[index] = quant
		if mx == 0 {
			state.lastForward = (0, 0)
			state.lastBackward = (0, 0)
		}
		guard let forwardRef = past, let backwardRef = future, let pic = current else { throw Failure.invalid }
		if state.refSkipped[index] { // the picture after it left this macroblock alone: the same holds here
			predict(from: forwardRef, into: pic, mx, my, mvs: [(0, 0), (0, 0), (0, 0), (0, 0)], fourVectors: false)
			return
		}
		if bits.flag() { // modb: nothing coded, direct mode without a delta
			try predictDirect(mx, my, delta: (0, 0), forwardRef, backwardRef, pic)
			return
		}
		let noPattern = bits.flag()
		var kind = 0 // 0 direct, 1 interpolate, 2 backward, 3 forward
		while kind < 3, !bits.flag() { kind += 1 }
		if kind == 3 { _ = bits.read(1) }
		let cbp = noPattern ? 0 : bits.read(6)
		if kind != 0, cbp != 0, bits.flag() { quant = min(max(quant + (bits.flag() ? 2 : -2), 1), 31) }
		state.quant[index] = quant
		switch kind {
		case 0:
			let dx = try readVectorComponent(fcode: 1, pred: 0), dy = try readVectorComponent(fcode: 1, pred: 0)
			try predictDirect(mx, my, delta: (dx, dy), forwardRef, backwardRef, pic)
		case 3:
			let f = try readForward()
			predict(from: forwardRef, into: pic, mx, my, mvs: [f, f, f, f], fourVectors: false)
		case 2:
			let b = try readBackward()
			predict(from: backwardRef, into: pic, mx, my, mvs: [b, b, b, b], fourVectors: false)
		default:
			let f = try readForward()
			let b = try readBackward()
			predict(from: forwardRef, into: pic, mx, my, mvs: [f, f, f, f], fourVectors: false)
			predict(from: backwardRef, into: pic, mx, my, mvs: [b, b, b, b], fourVectors: false, average: true)
		}
		for b in 0..<6 where (cbp >> (5 - b)) & 1 == 1 { try decodeInterBlock(b, mx, my, quant: quant) }
	}

	private func readForward() throws -> (Int, Int) {
		let x = try readVectorComponent(fcode: header.fcodeForward, pred: state.lastForward.0)
		let y = try readVectorComponent(fcode: header.fcodeForward, pred: state.lastForward.1)
		state.lastForward = (x, y)
		return (x, y)
	}

	private func readBackward() throws -> (Int, Int) {
		let x = try readVectorComponent(fcode: header.fcodeBackward, pred: state.lastBackward.0)
		let y = try readVectorComponent(fcode: header.fcodeBackward, pred: state.lastBackward.1)
		state.lastBackward = (x, y)
		return (x, y)
	}

	/// Direct mode (ISO/IEC 14496-2 clause 7.5.9.5): the vectors of the macroblock in the next reference picture, scaled by time.
	private func predictDirect(_ mx: Int, _ my: Int, delta: (Int, Int), _ forwardRef: MPEG4Picture, _ backwardRef: MPEG4Picture, _ pic: MPEG4Picture) throws {
		let index = my * layer.mbWidth + mx
		let trb = pbTime, trd = ppTime
		guard trd > 0 else { throw Failure.invalid }
		var fwd: [(Int, Int)] = [], bwd: [(Int, Int)] = []
		for b in 0..<4 {
			let vx = Int(state.refMV[index * 8 + b * 2]), vy = Int(state.refMV[index * 8 + b * 2 + 1])
			let fx = trb * vx / trd + delta.0, fy = trb * vy / trd + delta.1
			fwd.append((fx, fy))
			bwd.append((delta.0 == 0 ? (trb - trd) * vx / trd : fx - vx, delta.1 == 0 ? (trb - trd) * vy / trd : fy - vy))
		}
		predict(from: forwardRef, into: pic, mx, my, mvs: fwd, fourVectors: true)
		predict(from: backwardRef, into: pic, mx, my, mvs: bwd, fourVectors: true, average: true)
	}
}
