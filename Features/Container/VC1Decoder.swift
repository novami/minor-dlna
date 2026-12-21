import Foundation

/// A decoder for VC-1 (SMPTE ST 421) video of the simple, main and advanced profile, written from the published standard.
nonisolated final class VC1Decoder {
	// No runtime exclusivity checks on the decoder's state and frames: one thread uses them and the checks doubled the decode time.
	nonisolated(unsafe) static var debug = false
	@exclusivity(unchecked) var sequence: VC1Sequence?
	@exclusivity(unchecked) var reference: VC1Frame?
	@exclusivity(unchecked) var previousAnchor: VC1Frame?
	@exclusivity(unchecked) var held: VC1Frame?
	@exclusivity(unchecked) var remappedReference: VC1Frame?
	@exclusivity(unchecked) var source = VC1Frame(mbWidth: 1, mbHeight: 1, width: 16, height: 16)
	@exclusivity(unchecked) var interpolator = VC1Interpolator()
	@exclusivity(unchecked) var forwardX: [Int16] = []
	@exclusivity(unchecked) var forwardY: [Int16] = []
	@exclusivity(unchecked) var backwardX: [Int16] = []
	@exclusivity(unchecked) var backwardY: [Int16] = []
	@exclusivity(unchecked) var scaleFactor = 0
	@exclusivity(unchecked) var contextForward = VC1Vectors()
	@exclusivity(unchecked) var contextBackward = VC1Vectors()
	/// Forward and backward prediction context of the field being decoded.
	@exclusivity(unchecked) var contextFields = (VC1FieldMotion(), VC1FieldMotion())
	/// The data of the second field of the picture being decoded.
	@exclusivity(unchecked) var secondField: VC1Bits?
	@exclusivity(unchecked) var chromaOpposite: [Bool] = []
	@exclusivity(unchecked) var current = VC1Frame(mbWidth: 1, mbHeight: 1, width: 16, height: 16)
	@exclusivity(unchecked) var bits = VC1Bits([])
	@exclusivity(unchecked) var header = VC1PictureHeader()
	@exclusivity(unchecked) var lastRounding = 1
	@exclusivity(unchecked) var frameLevelFlags = false

	// Block level state of the picture being decoded; luma blocks first, then Cb, then Cr blocks.
	@exclusivity(unchecked) var mbW = 0
	@exclusivity(unchecked) var mbH = 0
	@exclusivity(unchecked) var lumaW = 0
	@exclusivity(unchecked) var chromaBase = 0
	@exclusivity(unchecked) var chromaCount = 0
	@exclusivity(unchecked) var dcQ: [Int32] = []
	@exclusivity(unchecked) var acRow: [Int16] = []
	@exclusivity(unchecked) var acColumn: [Int16] = []
	@exclusivity(unchecked) var blockIntra: [Bool] = []
	@exclusivity(unchecked) var stepDC: [Int16] = []
	@exclusivity(unchecked) var stepAC: [Int16] = []
	@exclusivity(unchecked) var codedBlock: [Bool] = []
	@exclusivity(unchecked) var blockQuad: [UInt8] = []
	@exclusivity(unchecked) var blockType: [UInt8] = []
	@exclusivity(unchecked) var chromaMotionX: [Int16] = []
	@exclusivity(unchecked) var chromaMotionY: [Int16] = []
	@exclusivity(unchecked) var levelBits = 0
	@exclusivity(unchecked) var runBits = 0
	@exclusivity(unchecked) var firstMode3 = true
	/// The quantizer of the macroblock comes from VOPDQUANT, which takes no half step (7.1.1.7).
	@exclusivity(unchecked) var alternateQuantizer = false
	@exclusivity(unchecked) var intraOffset = 128
	@exclusivity(unchecked) var defaultPredictor = false
	@exclusivity(unchecked) var simpleDirection = false
	@exclusivity(unchecked) var overlapActive = false
	@exclusivity(unchecked) var overlapPlane: [[Int16]] = [[], [], []]
	@exclusivity(unchecked) var intraBlockMap: [Bool] = []
	@exclusivity(unchecked) var overlapFlags: [Bool] = []
	/// Per macroblock FIELDTX of an interlaced frame picture.
	@exclusivity(unchecked) var fieldTxMB: [Bool] = []
	/// Macroblock type of an interlaced frame P picture: 0 1-MV, 1 2 field MV, 2 4 frame MV, 3 4 field MV, 4 intra, 255 not decoded yet.
	@exclusivity(unchecked) var mbKind: [UInt8] = []
	/// The first prediction of a macroblock that is predicted from two pictures, all three planes.
	@exclusivity(unchecked) var savedPart = [UInt8](repeating: 0, count: 384)
	@exclusivity(unchecked) var workspace = [Int32](repeating: 0, count: 64)
	@exclusivity(unchecked) var quantized = [Int32](repeating: 0, count: 64)

	static let codedSets: [VC1VLC] = VC1Tables.coefficientSets.map { VC1VLC($0.code) }
	static let intraLumaDC = [VC1VLC(VC1Tables.dcLowLuma), VC1VLC(VC1Tables.dcHighLuma)]
	static let intraChromaDC = [VC1VLC(VC1Tables.dcLowChroma), VC1VLC(VC1Tables.dcHighChroma)]
	static let cbpIntra = VC1VLC(VC1Tables.cbpcyIntra)
	static let cbpInter = VC1Tables.cbpcyInter.map { VC1VLC($0) }
	/// The coded blocks of a macroblock for every block pattern.
	static let codedPatterns: [[Bool]] = (0..<64).map { pattern in (0..<6).map { (pattern >> (5 - $0)) & 1 == 1 } }
	static let mvCodes = VC1Tables.motionVector.map { VC1VLC($0) }
	static let scaleTable: [Int] = (0...63).map { $0 == 0 ? 0 : (262_144 + $0 / 2) / $0 }

	/// Sets the sequence parameters from the container: the 4 byte structure of the simple and main profile, or advanced profile data units.
	func configure(codecPrivate: [UInt8], width: Int, height: Int) throws {
		if codecPrivate.count >= 4, let start = Self.startCodes(codecPrivate).first(where: { $0.suffix == 0x0F }) {
			try parseUnits(Array(codecPrivate[start.offset...]))
		} else if codecPrivate.count >= 4 {
			// A BITMAPINFOHEADER of 40 bytes can precede the 4 byte structure.
			let offset = codecPrivate.count >= 44 ? 40 : 0
			sequence = try VC1Sequence(structC: Array(codecPrivate[offset...]), width: width, height: height)
		}
	}

	/// The sequence and entry point headers of an advanced profile stream with the picture size they give.
	static func sequenceHeader(in data: [UInt8]) -> (units: [UInt8], width: Int, height: Int)? {
		let codes = startCodes(data)
		guard let start = codes.first(where: { $0.suffix == 0x0F }) else { return nil }
		let end = codes.first { $0.offset > start.offset && $0.suffix != 0x0E }?.offset ?? data.count
		let units = Array(data[start.offset..<end])
		let decoder = VC1Decoder()
		guard (try? decoder.parseUnits(units)) != nil, let sequence = decoder.sequence else { return nil }
		return (units, sequence.width, sequence.height)
	}

	/// Whether this stream can be decoded: nil when it can, otherwise the reason.
	var unsupportedReason: String? {
		guard let s = sequence else { return "no sequence header" }
		if s.multires { return "multires" }
		if s.rangeReduction { return "range reduction" }
		if s.syncMarker { return "sync markers" }
		return nil
	}

	/// The pictures finished by one container packet, in display order.
	func decode(_ data: [UInt8]) throws -> [VC1Frame] {
		// Transport and elementary streams bring the sequence header in the stream itself.
		let startCodes = data.count > 3 && data[0] == 0 && data[1] == 0 && data[2] == 1
		if startCodes && (sequence == nil || sequence?.profile == .advanced) { return try parseUnits(data) }
		guard let sequence else { throw VC1Error.corrupt }
		if sequence.profile == .advanced {
			// Matroska and ASF carry the frame without a start code, transport streams and elementary streams with it.
			if data.count > 3, data[0] == 0, data[1] == 0, data[2] == 1 { return try parseUnits(data) }
			// The second field of a field pair follows with its own start code.
			let field = Self.startCodes(data).first { $0.suffix == 0x0C }
			secondField = field.map { VC1Bits(vc1Unescape(data[($0.offset + 4)...])) }
			return try decodePicture(VC1Bits(vc1Unescape(data[..<(field?.offset ?? data.count)])), simple: false, size: data.count)
		}
		return try decodePicture(VC1Bits(data), simple: true, size: data.count)
	}

	func flush() -> [VC1Frame] {
		defer { held = nil }
		return held.map { [$0.shown()] } ?? []
	}

	// MARK: Advanced profile data units

	struct StartCode { var offset: Int; var suffix: UInt8 }

	static func startCodes(_ data: [UInt8]) -> [StartCode] {
		var found: [StartCode] = []
		var i = 0
		while i + 3 < data.count {
			if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
				found.append(StartCode(offset: i, suffix: data[i + 3]))
				i += 4
			} else {
				i += 1
			}
		}
		return found
	}

	@discardableResult
	func parseUnits(_ data: [UInt8]) throws -> [VC1Frame] {
		let codes = Self.startCodes(data)
		var output: [VC1Frame] = []
		for (n, code) in codes.enumerated() {
			let end = n + 1 < codes.count ? codes[n + 1].offset : data.count
			var payload = Array(data[(code.offset + 4)..<end])
			while payload.last == 0 { payload.removeLast() }
			var b = VC1Bits(vc1Unescape(payload[...]))
			switch code.suffix {
			case 0x0F:
				sequence = try VC1Sequence(advanced: &b)
			case 0x0E:
				try sequence?.entryPoint(&b)
			case 0x0D:
				secondField = nil
				if n + 1 < codes.count && codes[n + 1].suffix == 0x0C {
					let from = codes[n + 1].offset + 4, to = n + 2 < codes.count ? codes[n + 2].offset : data.count
					secondField = VC1Bits(vc1Unescape(data[from..<to]))
				}
				output += try decodePicture(b, simple: false, size: payload.count)
			case 0x0B:
				throw VC1Error.unsupported("slices")
			default:
				break
			}
		}
		return output
	}
}
