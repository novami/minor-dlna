import Foundation

/// Decoder of MPEG-4 Part 2 video (the codec of DivX and Xvid), written from ISO/IEC 14496-2.
/// Progressive rectangular video: I, P and B pictures, half and quarter sample motion, four vectors per macroblock,
/// AC prediction and both quantisation methods. Interlaced, sprite, data partitioned and scalable streams are refused.
nonisolated final class MPEG4Decoder {
	enum Failure: Error { case unsupported, invalid }

	struct Layer {
		var width = 0, height = 0
		var mbWidth = 0, mbHeight = 0
		var resolution = 1, timeBits = 1
		var quantType = 0
		var intraMatrix = MPEG4Tables.defaultIntraMatrix, interMatrix = MPEG4Tables.defaultInterMatrix
		var quarterSample = false
		var resyncDisabled = true
		var verid = 1
		var lowDelay = false
	}

	/// What the header of one picture says.
	struct VOPHeader {
		var type = 0 // 0 I, 1 P, 2 B
		var coded = true
		var rounding = 0
		var intraDCThreshold = 0
		var quant = 1
		var fcodeForward = 1, fcodeBackward = 1
		var time = 0
	}

	private(set) var layer = Layer()
	var haveLayer = false
	var bits = MPEG4Bits([])
	var header = VOPHeader()
	var past: MPEG4Picture?
	var future: MPEG4Picture?
	var current: MPEG4Picture?
	var output: [MPEG4Picture] = []
	var pending: MPEG4Picture?
	var state = MPEG4MacroblockState()

	// Time model for direct mode (ISO/IEC 14496-2 clause 7.6.7).
	var timeBase = 0, lastTimeBase = 0, lastNonBTime = 0, ppTime = 0, pbTime = 0

	static let mcbpcI = MPEG4VLC(MPEG4Tables.mcbpcI, stride: 4, escape: (1, 9))
	static let mcbpcP = MPEG4VLC(MPEG4Tables.mcbpcP, stride: 4, escape: (1, 9))
	static let cbpy = MPEG4VLC(MPEG4Tables.cbpy, stride: 4)
	static let mvd = MPEG4VLC(MPEG4Tables.mvd, stride: 3)
	static let dcLuma = MPEG4VLC(MPEG4Tables.dcSizeLuma, stride: 3)
	static let dcChroma = MPEG4VLC(MPEG4Tables.dcSizeChroma, stride: 3)

	init() {}

	// MARK: Chunks

	/// Decodes the pictures in one packet; the result are the pictures ready for display, in order.
	func decode(_ data: [UInt8]) throws -> [MPEG4Picture] {
		output = []
		var i = 0
		var starts: [(code: Int, at: Int)] = []
		while i + 3 < data.count {
			if data[i] == 0, data[i + 1] == 0, data[i + 2] == 1 {
				starts.append((Int(data[i + 3]), i + 4))
				i += 4
			} else {
				i += 1
			}
		}
		for (n, s) in starts.enumerated() {
			let end = n + 1 < starts.count ? starts[n + 1].at - 4 : data.count
			let chunk = Array(data[s.at..<end])
			if (0x20...0x2F).contains(s.code) {
				bits = MPEG4Bits(chunk)
				try parseLayer()
			} else if s.code == 0xB3, haveLayer { // group of VOPs: the time base restarts at its time code
				bits = MPEG4Bits(chunk)
				let hours = bits.read(5), minutes = bits.read(6)
				_ = bits.read(1)
				timeBase = bits.read(6) + 60 * (minutes + 60 * hours)
			} else if s.code == 0xB6 {
				guard haveLayer else { continue }
				bits = MPEG4Bits(chunk)
				try decodePicture()
			}
		}
		return output
	}

	/// The picture held back for reordering, at the end of the stream.
	func flush() -> [MPEG4Picture] {
		defer { pending = nil }
		return pending.map { [$0] } ?? []
	}

	/// Whether the headers of `data` describe a stream this decoder can decode; the first layer header is enough.
	static func supports(_ data: [UInt8]) -> Bool {
		let d = MPEG4Decoder()
		_ = try? d.decode(data)
		return d.haveLayer
	}

	// MARK: Layer header

	private func parseLayer() throws {
		var l = Layer()
		_ = bits.read(1) // random_accessible_vol
		_ = bits.read(8) // video_object_type_indication
		if bits.flag() { // is_object_layer_identifier
			l.verid = bits.read(4)
			_ = bits.read(3)
		}
		if bits.read(4) == 15 { _ = bits.read(16) } // aspect ratio
		if bits.flag() { // vol_control_parameters
			_ = bits.read(2)
			l.lowDelay = bits.flag()
			if bits.flag() { _ = bits.read(15 + 1 + 15 + 1 + 15 + 1 + 3 + 11 + 1 + 15 + 1) }
		}
		guard bits.read(2) == 0 else { throw Failure.unsupported } // rectangular only
		_ = bits.read(1)
		l.resolution = bits.read(16)
		_ = bits.read(1)
		if bits.flag() { _ = bits.read(Self.bitsFor(l.resolution)) } // fixed_vop_rate
		l.timeBits = Self.bitsFor(l.resolution)
		_ = bits.read(1)
		l.width = bits.read(13)
		_ = bits.read(1)
		l.height = bits.read(13)
		_ = bits.read(1)
		guard !bits.flag() else { throw Failure.unsupported } // interlaced
		_ = bits.read(1) // obmc_disable
		guard bits.read(l.verid == 1 ? 1 : 2) == 0 else { throw Failure.unsupported } // sprites
		if bits.flag() { _ = bits.read(8) } // not_8_bit
		l.quantType = bits.read(1)
		if l.quantType == 1 {
			if bits.flag() { l.intraMatrix = readMatrix() }
			if bits.flag() { l.interMatrix = readMatrix() }
		}
		if l.verid != 1 { l.quarterSample = bits.flag() }
		guard bits.flag() else { throw Failure.unsupported } // complexity estimation header
		l.resyncDisabled = bits.flag()
		guard !bits.flag() else { throw Failure.unsupported } // data partitioning
		if l.verid != 1 {
			guard !bits.flag(), !bits.flag() else { throw Failure.unsupported } // newpred, reduced resolution
		}
		guard !bits.flag() else { throw Failure.unsupported } // scalability
		guard l.width > 0, l.height > 0, l.resolution > 0, !bits.overrun else { throw Failure.invalid }
		l.mbWidth = (l.width + 15) / 16
		l.mbHeight = (l.height + 15) / 16
		let changed = !haveLayer || layer.mbWidth != l.mbWidth || layer.mbHeight != l.mbHeight
		layer = l
		haveLayer = true
		if changed {
			past = nil
			future = nil
			pending = nil
			state = MPEG4MacroblockState(mbWidth: l.mbWidth, mbHeight: l.mbHeight)
		}
	}

	private func readMatrix() -> [Int] {
		var m = [Int](repeating: 0, count: 64)
		var last = 0
		for i in 0..<64 {
			let v = bits.read(8)
			if v == 0 {
				for k in i..<64 { m[MPEG4Tables.zigzag[k]] = last }
				break
			}
			m[MPEG4Tables.zigzag[i]] = v
			last = v
		}
		return m
	}

	static func bitsFor(_ resolution: Int) -> Int {
		var n = 1
		while (1 << n) < resolution { n += 1 }
		return n
	}
}
