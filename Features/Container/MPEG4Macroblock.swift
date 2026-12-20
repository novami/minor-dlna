import Foundation

/// What is remembered about the macroblocks of the picture being decoded: prediction data and vectors.
nonisolated struct MPEG4MacroblockState {
	var mbWidth = 0, mbHeight = 0
	var intra: [Bool] = []
	var quant: [Int] = []
	var packet: [Int] = []
	/// Vectors of the four luma blocks of every macroblock, x and y.
	var mv: [Int32] = []
	/// Reconstructed DC values of the blocks (luma in a grid of 2x2 per macroblock, then the two chroma planes).
	var dcY: [Int32] = [], dcU: [Int32] = [], dcV: [Int32] = []
	/// First column and first row of the quantised coefficients of the blocks, 16 values each.
	var acY: [Int16] = [], acU: [Int16] = [], acV: [Int16] = []
	/// The vectors and types of the last P picture, for direct mode.
	var refMV: [Int32] = []
	var refIntra: [Bool] = []
	var refSkipped: [Bool] = []
	var skipped: [Bool] = []
	/// Vector predictors of B pictures, forward and backward.
	var lastForward = (0, 0), lastBackward = (0, 0)

	init() {}

	init(mbWidth: Int, mbHeight: Int) {
		self.mbWidth = mbWidth
		self.mbHeight = mbHeight
		let n = mbWidth * mbHeight
		intra = [Bool](repeating: false, count: n)
		quant = [Int](repeating: 1, count: n)
		packet = [Int](repeating: -1, count: n)
		mv = [Int32](repeating: 0, count: n * 8)
		dcY = [Int32](repeating: 1024, count: n * 4)
		dcU = [Int32](repeating: 1024, count: n)
		dcV = [Int32](repeating: 1024, count: n)
		acY = [Int16](repeating: 0, count: n * 4 * 16)
		acU = [Int16](repeating: 0, count: n * 16)
		acV = [Int16](repeating: 0, count: n * 16)
		refMV = [Int32](repeating: 0, count: n * 8)
		refIntra = [Bool](repeating: true, count: n)
		refSkipped = [Bool](repeating: false, count: n)
		skipped = [Bool](repeating: false, count: n)
	}

	mutating func reset() {
		for i in 0..<packet.count {
			packet[i] = -1
			skipped[i] = false
		}
		lastForward = (0, 0)
		lastBackward = (0, 0)
	}
}

/// Largest level for each run and largest run for each level of a TCOEF table, used by the escape codes.
nonisolated struct MPEG4TcoefLimits {
	let vlc: MPEG4VLC
	var maxLevel = [[Int]](repeating: [Int](repeating: 0, count: 64), count: 2)
	var maxRun = [[Int]](repeating: [Int](repeating: 0, count: 64), count: 2)

	init(_ table: [Int32]) {
		vlc = MPEG4VLC(table, stride: 5, escape: (3, 7))
		for r in 0..<(table.count / 5) {
			let last = Int(table[r * 5 + 2]), run = Int(table[r * 5 + 3]), level = Int(table[r * 5 + 4])
			maxLevel[last][run] = max(maxLevel[last][run], level)
			maxRun[last][level] = max(maxRun[last][level], run)
		}
	}
}

nonisolated extension MPEG4Decoder {
	static let tcoefIntra = MPEG4TcoefLimits(MPEG4Tables.tcoefIntra)
	static let tcoefInter = MPEG4TcoefLimits(MPEG4Tables.tcoefInter)

	// MARK: Picture

	func decodePicture() throws {
		header = VOPHeader()
		header.type = bits.read(2)
		guard header.type <= 2 else { throw Failure.unsupported }
		var increments = 0
		while bits.flag() { increments += 1 }
		_ = bits.read(1)
		let increment = bits.read(layer.timeBits)
		_ = bits.read(1)
		updateTime(increments: increments, increment: increment)
		header.coded = bits.flag()
		let w = layer.mbWidth * 16, h = layer.mbHeight * 16
		guard header.coded else {
			// Nothing changed: the last picture is shown again.
			guard let last = future ?? past else { return }
			let c = last.copy()
			finish(c)
			return
		}
		if header.type == 1 { header.rounding = bits.read(1) }
		header.intraDCThreshold = bits.read(3)
		header.quant = bits.read(5)
		if header.type != 0 { header.fcodeForward = bits.read(3) }
		if header.type == 2 { header.fcodeBackward = bits.read(3) }
		guard header.quant > 0, header.fcodeForward > 0, header.fcodeBackward > 0, !bits.overrun else { throw Failure.invalid }
		if header.type != 0, future == nil { throw Failure.invalid }
		let picture = MPEG4Picture(width: w, height: h)
		current = picture
		state.reset()
		try decodeMacroblocks()
		finish(picture)
	}

	/// Keeps the picture as a reference when it is one and puts the pictures in display order.
	func finish(_ picture: MPEG4Picture) {
		if header.type == 2 {
			output.append(picture)
		} else {
			if let p = pending { output.append(p) }
			pending = picture
			past = future
			future = picture
		}
	}

	private func updateTime(increments: Int, increment: Int) {
		let res = layer.resolution
		if header.type != 2 {
			lastTimeBase = timeBase
			timeBase += increments
			header.time = timeBase * res + increment
			ppTime = header.time - lastNonBTime
			lastNonBTime = header.time
		} else {
			header.time = (lastTimeBase + increments) * res + increment
			pbTime = ppTime - (lastNonBTime - header.time)
		}
	}

	// MARK: Macroblocks

	func decodeMacroblocks() throws {
		var packetID = 0
		var quant = header.quant
		var firstOfPacket = 0
		for my in 0..<layer.mbHeight {
			for mx in 0..<layer.mbWidth {
				let index = my * layer.mbWidth + mx
				if !layer.resyncDisabled, index > 0, index >= firstOfPacket, let (q, number) = try resync(quant: quant) {
					quant = q
					packetID += 1
					firstOfPacket = number
				}
				state.packet[index] = packetID
				if index < firstOfPacket {
					// Between the end of a packet and the start of the next only macroblocks without data can lie.
					try skipMacroblock(mx, my)
				} else if header.type == 2 {
					try decodeBMacroblock(mx, my, quant: &quant)
				} else {
					try decodeIPMacroblock(mx, my, quant: &quant)
				}
				if bits.overrun {
					throw Failure.invalid
				}
			}
		}
		if header.type != 2 {
			state.refMV = state.mv
			state.refIntra = state.intra
			state.refSkipped = state.skipped
		}
	}

	/// A macroblock that carries no data.
	private func skipMacroblock(_ mx: Int, _ my: Int) throws {
		let index = my * layer.mbWidth + mx
		state.intra[index] = false
		if header.type == 2 {
			guard let forwardRef = past, let pic = current else { throw Failure.invalid }
			predict(from: forwardRef, into: pic, mx, my, mvs: [(0, 0), (0, 0), (0, 0), (0, 0)], fourVectors: false)
		} else {
			state.skipped[index] = true
			setVectors(index, 0, 0, all: true)
			resetIntraState(mx, my)
			predictInter(mx, my, mvs: [(0, 0), (0, 0), (0, 0), (0, 0)], fourVectors: false)
		}
	}

	/// Handles a resync marker before a macroblock: the quantiser and the number of the macroblock the packet starts with, nil without a marker.
	private func resync(quant: Int) throws -> (Int, Int)? {
		let save = bits.position
		// Stuffing: a zero bit and ones up to the byte boundary.
		let pad = 8 - (bits.position & 7)
		if bits.peek(pad) == (1 << (pad - 1)) - 1 { bits.skip(pad) }
		let prefix: Int
		switch header.type {
		case 0: prefix = 16
		case 1: prefix = 15 + header.fcodeForward
		default: prefix = 15 + max(header.fcodeForward, header.fcodeBackward, 2)
		}
		guard bits.remaining > prefix + 1, bits.peek(prefix + 1) == 1 else {
			bits.seek(bit: save)
			return nil
		}
		bits.skip(prefix + 1)
		let number = bits.read(Self.bitsFor(layer.mbWidth * layer.mbHeight))
		let q = bits.read(5)
		if bits.flag() { // header_extension_code
			while bits.flag() {}
			_ = bits.read(1)
			_ = bits.read(layer.timeBits)
			_ = bits.read(1)
			_ = bits.read(2)
			_ = bits.read(3)
			if header.type != 0 { _ = bits.read(3) }
			if header.type == 2 { _ = bits.read(3) }
		}
		guard number < layer.mbWidth * layer.mbHeight else { throw Failure.invalid }
		return (max(q, 1), number)
	}
}
