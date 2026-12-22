import Foundation

nonisolated enum VC1Error: Error {
	case unsupported(String)
	case corrupt
}

/// The sequence level parameters of SMPTE ST 421 (VC-1) with the entry point parameters that follow them in the advanced profile.
nonisolated struct VC1Sequence {
	enum Profile { case simple, main, advanced }

	var profile: Profile = .main
	var width = 0
	var height = 0
	var loopFilter = false
	var multires = false
	var fastUVMC = false
	var extendedMV = false
	var extendedDMV = false
	var dquant = 0
	var vstransform = false
	var overlap = false
	var syncMarker = false
	var rangeReduction = false
	var maxBFrames = 0
	var quantizer = 0
	var frameInterpolation = false
	// Advanced profile only.
	var postProcessing = false
	var pullDown = false
	var interlace = false
	var frameCounter = false
	var progressiveSegmented = false
	var hrdBuckets = 0
	var panScan = false
	var referenceDistance = false
	var rangeMapY: Int?
	var rangeMapUV: Int?

	var mbWidth: Int { (width + 15) / 16 }
	var mbHeight: Int { (height + 15) / 16 }

	/// The 32 bit structure that the container carries for the simple and main profile.
	init(structC bytes: [UInt8], width: Int, height: Int) throws {
		guard bytes.count >= 4 else { throw VC1Error.corrupt }
		var b = PictureBits(bytes)
		switch b.read(4) {
		case 0: profile = .simple
		case 4: profile = .main
		default: throw VC1Error.unsupported("profile")
		}
		b.skip(8) // post processing indicators
		loopFilter = b.flag()
		b.skip(1)
		multires = b.flag()
		b.skip(1)
		fastUVMC = b.flag()
		extendedMV = b.flag()
		dquant = b.read(2)
		vstransform = b.flag()
		b.skip(1)
		overlap = b.flag()
		syncMarker = b.flag()
		rangeReduction = b.flag()
		maxBFrames = b.read(3)
		quantizer = b.read(2)
		frameInterpolation = b.flag()
		// Streams of pre-release encoders clear the last reserved bit and use a syntax that differs from the standard.
		guard b.flag() else { throw VC1Error.unsupported("pre-release stream") }
		self.width = width
		self.height = height
	}

	/// The advanced profile sequence header, `bits` is positioned after the start code.
	init(advanced bits: inout PictureBits) throws {
		profile = .advanced
		guard bits.read(2) == 3 else { throw VC1Error.unsupported("profile") }
		bits.skip(3 + 2 + 3 + 5)
		postProcessing = bits.flag()
		width = bits.read(12) * 2 + 2
		height = bits.read(12) * 2 + 2
		pullDown = bits.flag()
		interlace = bits.flag()
		frameCounter = bits.flag()
		frameInterpolation = bits.flag()
		bits.skip(1)
		progressiveSegmented = bits.flag()
		if bits.flag() { // display extension
			bits.skip(28)
			if bits.flag() && bits.read(4) == 15 { bits.skip(16) }
			if bits.flag() { bits.skip(bits.flag() ? 16 : 12) }
			if bits.flag() { bits.skip(24) }
		}
		if bits.flag() { // HRD parameters
			hrdBuckets = bits.read(5)
			bits.skip(8 + 32 * hrdBuckets)
		}
		if bits.overrun { throw VC1Error.corrupt }
	}

	mutating func entryPoint(_ bits: inout PictureBits) throws {
		bits.skip(2)
		panScan = bits.flag()
		referenceDistance = bits.flag()
		loopFilter = bits.flag()
		fastUVMC = bits.flag()
		extendedMV = bits.flag()
		dquant = bits.read(2)
		vstransform = bits.flag()
		overlap = bits.flag()
		quantizer = bits.read(2)
		if hrdBuckets > 0 { bits.skip(8 * hrdBuckets) }
		if bits.flag() {
			width = bits.read(12) * 2 + 2
			height = bits.read(12) * 2 + 2
		}
		extendedDMV = extendedMV && bits.flag()
		rangeMapY = bits.flag() ? bits.read(3) : nil
		rangeMapUV = bits.flag() ? bits.read(3) : nil
		if bits.overrun { throw VC1Error.corrupt }
	}
}

/// Motion compensation mode of a P or B picture.
nonisolated enum VC1MotionMode { case quarter, halfPel, halfPelBilinear, mixed }

/// The picture layer parameters.
nonisolated struct VC1PictureHeader {
	enum Kind { case intra, predicted, bidirectional, biIntra, skipped }

	var kind = Kind.intra
	var pqIndex = 0
	var pquant = 0
	var halfQP = false
	var uniform = true
	var mvRange = 0
	var motion = VC1MotionMode.quarter
	var intensity: (scale: Int, shift: Int)?
	var mvTable = 0
	var cbpTable = 0
	var transformFrame = false
	var transformType = 0
	var acIndexChroma = 0
	var acIndexLuma = 0
	var dcTable = 0
	var rangeReductionFrame = false
	/// FCM: the picture is an interlaced frame, or a pair of field pictures.
	var frameInterlace = false
	var fieldPair = false
	// Field pictures.
	var topFieldFirst = true
	var secondField = false
	/// 0 for the top field, 1 for the bottom field.
	var parity = 0
	var referenceDistance = 0
	var twoReferences = false
	/// REFFIELD of a P field with one reference: the field of the same polarity.
	var sameReference = false
	var fieldIntensity: [(scale: Int, shift: Int)?] = [nil, nil]
	var forwardBlocks: [Bool]?
	var rounding = 0
	var overlapMode = 0
	var multiresIndex = 0
	var fractionNumerator = 1
	var fractionDenominator = 2
	// Macroblock quantizer signalling.
	var dquantFrame = false
	var dqProfile = 0
	var dqEdge = 0
	var dqBilevel = false
	var altPQuant = 0
	// Bitplanes, nil when coded raw at the macroblock layer.
	var skip: [Bool]?
	var mvType: [Bool]?
	var acPred: [Bool]?
	var overFlags: [Bool]?
	var direct: [Bool]?
	var skipRaw = false
	var mvTypeRaw = false
	var acPredRaw = false
	var overFlagsRaw = false
	var directRaw = false
	var fieldTx: [Bool]?
	var fourMVSwitch = false
	var mbModeTable = 0
	var twoMVBPTable = 0
	var fourMVBPTable = 0
	var fieldTxRaw = false
}

/// The bitplane coding of section 8.7.
nonisolated enum VC1Bitplane {
	private static let modeCode = VC1Tables.Code(codes: [2, 3, 2, 3, 1, 1, 0], sizes: [2, 2, 3, 3, 3, 4, 4])
	private static let modes = VC1VLC(modeCode)
	private static let pair = VC1VLC(VC1Tables.Code(codes: [0, 4, 5, 3], sizes: [1, 3, 3, 2]), symbols: [0, 1, 2, 3])
	private static let tiles = VC1VLC(VC1Tables.tile6, symbols: VC1Tables.tile6Symbols.map { Int($0) })

	/// The plane in macroblock order, or nil for raw mode where the bits come with each macroblock.
	static func decode(_ bits: inout PictureBits, columns: Int, rows: Int) throws -> [Bool]? {
		let invert = bits.flag()
		guard let mode = modes.read(&bits) else { throw VC1Error.corrupt }
		var plane = [Bool](repeating: false, count: columns * rows)
		switch mode {
		case 0, 4: try normal2(&bits, &plane)
		case 1, 5: try normal6(&bits, &plane, columns: columns, rows: rows)
		case 2: rowSkip(&bits, &plane, x0: 0, columns: columns, rows: rows, stride: columns, count: rows)
		case 3: columnSkip(&bits, &plane, x0: 0, columns: columns, rows: rows, stride: columns, count: columns)
		default: return nil
		}
		if mode == 4 || mode == 5 {
			// Differential modes: the invert flag is the predictor of the first bit.
			for y in 0..<rows {
				for x in 0..<columns {
					let predictor: Bool
					if x == 0 && y == 0 {
						predictor = invert
					} else if y == 0 {
						predictor = plane[x - 1]
					} else if x == 0 {
						predictor = plane[(y - 1) * columns]
					} else {
						predictor = plane[y * columns + x - 1] != plane[(y - 1) * columns + x] ? invert : plane[(y - 1) * columns + x]
					}
					plane[y * columns + x] = plane[y * columns + x] != predictor
				}
			}
		} else if invert {
			for i in 0..<plane.count { plane[i].toggle() }
		}
		if bits.overrun { throw VC1Error.corrupt }
		return plane
	}

	private static func normal2(_ bits: inout PictureBits, _ plane: inout [Bool]) throws {
		var i = 0
		if plane.count % 2 == 1 {
			plane[0] = bits.flag()
			i = 1
		}
		while i < plane.count {
			guard let v = pair.read(&bits) else { throw VC1Error.corrupt }
			plane[i] = v & 1 == 1
			plane[i + 1] = v & 2 == 2
			i += 2
		}
	}

	private static func normal6(_ bits: inout PictureBits, _ plane: inout [Bool], columns: Int, rows: Int) throws {
		let vertical = rows % 3 == 0 && columns % 3 != 0
		let tileW = vertical ? 2 : 3
		let tileH = vertical ? 3 : 2
		let x0 = vertical ? columns % 2 : columns % 3
		let y0 = vertical ? 0 : rows % 2
		var y = y0
		while y < rows {
			var x = x0
			while x < columns {
				guard var code = tiles.read(&bits) else { throw VC1Error.corrupt }
				if code == 64 {
					let c = bits.read(5)
					code = c.nonzeroBitCount == 3 ? c : c + 32
				} else if code == 65 {
					guard let c = tiles.read(&bits), c < 64 else { throw VC1Error.corrupt }
					code = 63 - c
				}
				for i in 0..<6 { plane[(y + i / tileW) * columns + x + i % tileW] = (code >> i) & 1 == 1 }
				x += tileW
			}
			y += tileH
		}
		if x0 > 0 { columnSkip(&bits, &plane, x0: 0, columns: columns, rows: rows, stride: columns, count: x0) }
		if y0 > 0 { rowSkip(&bits, &plane, x0: x0, columns: columns, rows: rows, stride: columns, count: y0) }
	}

	private static func rowSkip(_ bits: inout PictureBits, _ plane: inout [Bool], x0: Int, columns: Int, rows: Int, stride: Int, count: Int) {
		for y in 0..<count where bits.flag() {
			for x in x0..<columns { plane[y * stride + x] = bits.flag() }
		}
	}

	private static func columnSkip(_ bits: inout PictureBits, _ plane: inout [Bool], x0: Int, columns: Int, rows: Int, stride: Int, count: Int) {
		for x in x0..<(x0 + count) where bits.flag() {
			for y in 0..<rows { plane[y * stride + x] = bits.flag() }
		}
	}
}
