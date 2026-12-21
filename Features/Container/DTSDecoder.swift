import Foundation
import Synchronization

/// Decoder of the DTS core (ETSI TS 102 114, clause 5 and annex C), written from the specification.
/// The two vector quantizer books of annex D.10 are not part of the public text: high frequency subbands that use them stay silent
/// and the prediction of ADPCM subbands is left out. Extensions (XCH, X96, XLL) are ignored.
nonisolated final class DTSDecoder: AudioDecoder {
	enum Failure: Error { case invalid, unsupported }

	let channels: Int
	let sampleRate: Double
	/// A frame had subbands with ADPCM prediction, whose coefficients are in a book that is not public: such audio decodes wrongly.
	private(set) var usesPrediction = false

	private struct Channel {
		var bank = DTSFilterBank()
		var activeBands = 0
	}
	private var state: [Channel] = Array(repeating: Channel(), count: 5)
	private var lfe = DTSLFE()
	private let rate: Int
	private static let sampleRates = [0, 8000, 16000, 32000, 0, 0, 11025, 22050, 44100, 0, 0, 12000, 24000, 48000, 0, 0]
	private static let primaryChannels = [1, 2, 2, 2, 2, 3, 3, 4, 4, 5]
	/// Output order (L R C Ls Rs) from the order of the bit stream, by AMODE.
	private static let order: [[Int]] = [[0], [0, 1], [0, 1], [0, 1], [0, 1], [1, 2, 0], [0, 1, 2], [1, 2, 0, 3], [0, 1, 2, 3], [1, 2, 0, 3, 4]]
	private static let adjust: [Double] = [1, 1.125, 1.25, 1.4375]
	/// Levels of the quantizers by ABITS, and the number of code books in the group of each.
	private static let levels = [0, 3, 5, 7, 9, 13, 17, 25, 33, 65, 129]
	private static let groupSize = [0, 2, 4, 4, 4, 4, 8, 8, 8, 8, 8]
	private static let outputScale = 1.0 / 32768 / 2.0.squareRoot()
	private static let lfeScale = 1.0 / 32768 / 256

	init?(track: MediaTrack) {
		guard let c = track.channels, (1...6).contains(c) else { return nil }
		channels = c
		rate = track.sampleRate ?? 48_000
		sampleRate = Double(rate)
	}

	// MARK: Frame

	func decode(_ packet: [UInt8]) throws -> [Float] {
		var out: [Float] = []
		var at = 0
		// A packet may hold several frames, and extension data after the core.
		repeat {
			let size = at + 8 < packet.count && packet[at] == 0x7F && packet[at + 1] == 0xFE
				? (Int(packet[at + 5] & 3) << 12 | Int(packet[at + 6]) << 4 | Int(packet[at + 7] >> 4)) + 1 : packet.count - at
			out += try decodeFrame(Array(packet[at..<min(at + max(size, 1), packet.count)]))
			at += size
		} while at + 8 < packet.count && packet[at] == 0x7F && packet[at + 1] == 0xFE && packet[at + 2] == 0x80 && packet[at + 3] == 0x01
		return out
	}

	private func decodeFrame(_ frame: [UInt8]) throws -> [Float] {
		var bits = DTSBits(try Self.unpack(frame))
		guard bits.read(32) == 0x7FFE8001 else { throw Failure.invalid }
		_ = bits.read(1) // FTYPE
		_ = bits.read(5) // SHORT
		let cpf = bits.read(1)
		let blocks = bits.read(7) + 1
		let frameSize = bits.read(14) + 1
		let amode = bits.read(6)
		let sfreq = bits.read(4)
		let rateIndex = bits.read(5)
		_ = bits.read(1)
		let dynf = bits.read(1)
		_ = bits.read(3) // TIMEF, AUXF, HDCD
		_ = bits.read(3) // EXT_AUDIO_ID
		_ = bits.read(1) // EXT_AUDIO
		let aspf = bits.read(1)
		let lff = bits.read(2)
		_ = bits.read(1) // HFLAG
		if cpf == 1 { _ = bits.read(16) }
		let perfect = bits.read(1) == 1
		let vernum = bits.read(4)
		_ = bits.read(2 + 3) // CHIST, PCMR
		let sumFront = bits.read(1) == 1, sumSurround = bits.read(1) == 1
		_ = bits.read(4) // DIALNORM
		guard blocks >= 6, frameSize >= 96, vernum <= 8, amode < Self.order.count, lff != 3, Self.sampleRates[sfreq] > 0 else { throw Failure.unsupported }

		// Primary audio coding header.
		let subframes = bits.read(4) + 1
		let primary = bits.read(3) + 1
		guard primary == Self.primaryChannels[amode] else { throw Failure.unsupported }
		var subs = [Int](), vqStart = [Int](), joinx = [Int](), thuff = [Int](), shuff = [Int](), bhuff = [Int]()
		for _ in 0..<primary { subs.append(bits.read(5) + 2) }
		for ch in 0..<primary { vqStart.append(min(bits.read(5) + 1, subs[ch])) }
		for _ in 0..<primary { joinx.append(bits.read(3)) }
		for _ in 0..<primary { thuff.append(bits.read(2)) }
		for _ in 0..<primary { shuff.append(bits.read(3)) }
		for _ in 0..<primary { bhuff.append(bits.read(3)) }
		var sel = [[Int]](repeating: [Int](repeating: 0, count: 26), count: primary)
		for n in 0..<10 {
			let width = n == 0 ? 1 : n < 5 ? 2 : 3
			for ch in 0..<primary { sel[ch][n] = bits.read(width) }
		}
		var adj = [[Double]](repeating: [Double](repeating: 1, count: 10), count: primary)
		for n in 0..<10 {
			let limit = n == 0 ? 1 : n < 5 ? 3 : 7
			for ch in 0..<primary where sel[ch][n] < limit { adj[ch][n] = Self.adjust[bits.read(2)] }
		}
		if cpf == 1 { _ = bits.read(16) }

		var pcm = [[Double]](repeating: [], count: primary)
		var lfePCM: [Double] = []
		let header = Header(primary: primary, subs: subs, vqStart: vqStart, joinx: joinx, thuff: thuff, shuff: shuff, bhuff: bhuff, sel: sel, adj: adj,
		                    lff: lff, aspf: aspf == 1, dynf: dynf == 1, cpf: cpf == 1, lossless: rateIndex == 0x1F, perfect: perfect,
		                    sumFront: sumFront || amode == 3, sumSurround: sumSurround, amode: amode)
		for _ in 0..<subframes {
			try subframe(&bits, header, &pcm, &lfePCM)
			if bits.overrun { throw Failure.invalid }
		}
		return interleave(pcm, lfePCM, amode: amode, lff: lff, blocks: blocks)
	}

	private struct Header {
		var primary: Int
		var subs: [Int], vqStart: [Int], joinx: [Int], thuff: [Int], shuff: [Int], bhuff: [Int]
		var sel: [[Int]]
		var adj: [[Double]]
		var lff: Int
		var aspf: Bool, dynf: Bool, cpf: Bool, lossless: Bool, perfect: Bool
		var sumFront: Bool, sumSurround: Bool
		var amode: Int
	}

	// MARK: Subframe

	/// What the side information of a subframe tells about its subbands.
	private struct SideInfo {
		var ssc: Int
		var abits: [[Int]], tmode: [[Int]]
		var scales: [[[Double]]]
		var joinScales: [[Double]]
		var range = 1.0
	}

	private func subframe(_ bits: inout DTSBits, _ h: Header, _ pcm: inout [[Double]], _ lfePCM: inout [Double]) throws {
		let side = try sideInformation(&bits, h)
		let n = h.primary
		let ssc = side.ssc
		// High frequency subbands by vector quantization: the vectors are in a book that is not public, so they stay silent.
		for ch in 0..<n { for _ in h.vqStart[ch]..<h.subs[ch] { _ = bits.read(10) } }

		// Low frequency effects.
		if h.lff > 0 {
			var samples: [Double] = []
			for _ in 0..<(2 * h.lff * ssc) { samples.append(Double(Int8(truncatingIfNeeded: bits.read(8)))) }
			let index = bits.read(8)
			let scale = Double(DTSTables.rms7[min(index, 127)]) * 0.035
			lfePCM += lfe.interpolate(samples.map { $0 * scale }, factor: h.lff == 1 ? 128 : 64)
		}

		var samples = try subbandSamples(&bits, h, side)
		let count = ssc * 8

		// Joint intensity coding, then sum and difference coding.
		var active = h.subs
		for ch in 0..<n where h.joinx[ch] > 0 {
			let source = h.joinx[ch] - 1
			guard source < n else { continue }
			if h.subs[ch] < h.subs[source] {
				for b in h.subs[ch]..<h.subs[source] { for m in 0..<count { samples[ch][b][m] = side.joinScales[ch][b] * samples[source][b][m] } }
			}
			active[ch] = max(h.subs[ch], h.subs[source])
		}
		let front = h.amode == 5 || h.amode == 7 || h.amode == 9 ? 1 : 0
		if h.sumFront, n >= front + 2 { sumDifference(&samples, front, front + 1, bands: min(active[front], active[front + 1]), count: count) }
		if h.sumSurround, h.amode == 8 || h.amode == 9 {
			let s = h.amode == 8 ? 2 : 3
			sumDifference(&samples, s, s + 1, bands: min(active[s], active[s + 1]), count: count)
		}

		// Filter bank.
		for ch in 0..<n {
			var line = [Double](repeating: 0, count: 32)
			for m in 0..<count {
				for b in 0..<32 { line[b] = b < active[ch] ? samples[ch][b][m] : 0 }
				state[ch].bank.synthesize(line, active: active[ch], perfect: h.perfect, into: &pcm[ch])
			}
			if side.range != 1 { for i in (pcm[ch].count - count * 32)..<pcm[ch].count { pcm[ch][i] *= side.range } }
		}
	}

	private func sideInformation(_ bits: inout DTSBits, _ h: Header) throws -> SideInfo {
		let ssc = bits.read(2) + 1
		_ = bits.read(3) // PSC
		let n = h.primary
		var pmode = [[Bool]](repeating: [Bool](repeating: false, count: 32), count: n)
		for ch in 0..<n { for b in 0..<h.subs[ch] { pmode[ch][b] = bits.read(1) == 1 } }
		for ch in 0..<n { for b in 0..<h.subs[ch] where pmode[ch][b] { _ = bits.read(12); usesPrediction = true } } // index into a book that is not public
		var abits = [[Int]](repeating: [Int](repeating: 0, count: 32), count: n)
		for ch in 0..<n {
			for b in 0..<h.vqStart[ch] {
				switch h.bhuff[ch] {
				case 0...4: abits[ch][b] = try Self.books.abits[h.bhuff[ch]].read(&bits)
				case 5: abits[ch][b] = bits.read(4)
				case 6: abits[ch][b] = bits.read(5)
				default: throw Failure.invalid
				}
				guard abits[ch][b] <= 26 else { throw Failure.invalid }
			}
		}
		var tmode = [[Int]](repeating: [Int](repeating: 0, count: 32), count: n)
		if ssc > 1 {
			for ch in 0..<n { for b in 0..<h.vqStart[ch] where abits[ch][b] > 0 { tmode[ch][b] = try Self.books.tmode[h.thuff[ch]].read(&bits) } }
		}
		var side = SideInfo(ssc: ssc, abits: abits, tmode: tmode, scales: [[[Double]]](repeating: [[Double]](repeating: [0, 0], count: 32), count: n),
		                    joinScales: [[Double]](repeating: [Double](repeating: 1, count: 32), count: n))
		for ch in 0..<n { try scaleFactors(&bits, h, ch, &side) }
		var joinShuff = [Int](repeating: 0, count: n)
		for ch in 0..<n where h.joinx[ch] > 0 { joinShuff[ch] = bits.read(3) }
		for ch in 0..<n where h.joinx[ch] > 0 {
			let source = h.joinx[ch] - 1
			guard source < n, joinShuff[ch] < 7 else { throw Failure.invalid }
			guard h.subs[ch] < h.subs[source] else { continue }
			for b in h.subs[ch]..<h.subs[source] {
				let symbol = joinShuff[ch] < 5 ? try Self.books.scales[joinShuff[ch]].read(&bits) : bits.read(joinShuff[ch] == 5 ? 6 : 7)
				guard symbol + 64 >= 0, symbol + 64 < DTSTables.joinScale.count else { throw Failure.invalid }
				side.joinScales[ch][b] = DTSTables.joinScale[symbol + 64]
			}
		}
		if h.dynf { side.range = Self.rangeMultiplier(bits.read(8)) }
		if h.cpf { _ = bits.read(16) }
		return side
	}

	private func scaleFactors(_ bits: inout DTSBits, _ h: Header, _ ch: Int, _ side: inout SideInfo) throws {
		guard h.shuff[ch] != 7 else { throw Failure.invalid }
		let table = h.shuff[ch] == 6 ? DTSTables.rms7 : DTSTables.rms6
		var sum = 0
		func next() throws -> Double {
			switch h.shuff[ch] {
			case 0...4: sum += try Self.books.scales[h.shuff[ch]].read(&bits)
			case 5: sum = bits.read(6)
			default: sum = bits.read(7)
			}
			guard sum >= 0, sum < table.count else { throw Failure.invalid }
			return Double(table[sum])
		}
		for b in 0..<h.vqStart[ch] where side.abits[ch][b] > 0 {
			side.scales[ch][b][0] = try next()
			if side.tmode[ch][b] > 0 { side.scales[ch][b][1] = try next() }
		}
		for b in h.vqStart[ch]..<h.subs[ch] { side.scales[ch][b][0] = try next() }
	}

	/// Dequantized samples of all subbands, [channel][subband][sample].
	private func subbandSamples(_ bits: inout DTSBits, _ h: Header, _ side: SideInfo) throws -> [[[Double]]] {
		let n = h.primary, ssc = side.ssc
		var samples = [[[Double]]](repeating: [[Double]](repeating: [Double](repeating: 0, count: ssc * 8), count: 32), count: n)
		let steps = h.lossless ? DTSTables.stepLossless : DTSTables.stepLossy
		for sub in 0..<ssc {
			for ch in 0..<n {
				for b in 0..<h.vqStart[ch] {
					let a = side.abits[ch][b]
					guard a > 0 else { continue }
					let values = try Self.audio(&bits, abits: a, sel: h.sel[ch][a - 1])
					let transient = side.tmode[ch][b] == 0 ? ssc : side.tmode[ch][b]
					var scale = Double(steps[a]) / 4_194_304 * side.scales[ch][b][sub < transient ? 0 : 1]
					if a <= 10 { scale *= h.adj[ch][a - 1] }
					for m in 0..<8 { samples[ch][b][sub * 8 + m] = scale * Double(values[m]) }
				}
			}
			if sub == ssc - 1 || h.aspf { _ = bits.read(16) } // DSYNC
		}
		return samples
	}

	private func sumDifference(_ s: inout [[[Double]]], _ l: Int, _ r: Int, bands: Int, count: Int) {
		for b in 0..<bands {
			for m in 0..<count {
				let a = s[l][b][m], c = s[r][b][m]
				s[l][b][m] = a + c
				s[r][b][m] = a - c
			}
		}
	}

	private static func rangeMultiplier(_ code: Int) -> Double { pow(10, Double(Int8(truncatingIfNeeded: code)) * 0.25 / 20) }

	// MARK: Quantization indexes

	/// The eight quantization indexes of one subband in one subsubframe.
	private static func audio(_ bits: inout DTSBits, abits a: Int, sel: Int) throws -> [Int] {
		if a > 10 {
			let width = a - 3
			return (0..<8).map { _ in bits.signed(width) }
		}
		let last = groupSize[a] - 1
		if sel > last { throw Failure.invalid }
		if sel < last { return try (0..<8).map { _ in try books.audio[a - 1][sel].read(&bits) } }
		if a >= 8 { return (0..<8).map { _ in bits.signed(a - 3) } } // not further encoded
		let n = levels[a]
		var width = 0
		var limit = 1
		for _ in 0..<4 { limit *= n }
		while 1 << width < limit { width += 1 }
		var out: [Int] = []
		for _ in 0..<2 {
			var code = bits.read(width)
			for _ in 0..<4 {
				out.append(code % n - (n - 1) / 2)
				code /= n
			}
			if code != 0 { throw Failure.invalid }
		}
		return out
	}

	// MARK: Output

	private func interleave(_ pcm: [[Double]], _ lfePCM: [Double], amode: Int, lff: Int, blocks: Int) -> [Float] {
		let length = blocks * 32
		var order = Self.order[amode]
		if channels == 6, amode == 9, lff > 0 { order.insert(-1, at: 3) }
		var out = [Float](repeating: 0, count: length * channels)
		for (slot, source) in order.enumerated() where slot < channels {
			let data = source < 0 ? lfePCM : pcm[source]
			let scale = source < 0 ? Self.lfeScale : Self.outputScale
			for i in 0..<min(length, data.count) { out[i * channels + slot] = Float(data[i] * scale) }
		}
		return out
	}

	// MARK: Framing

	/// The frame as 16-bit big endian words, from any of the four ways DTS is packed.
	private static func unpack(_ p: [UInt8]) throws -> [UInt8] {
		guard p.count > 8 else { throw Failure.invalid }
		switch (p[0], p[1], p[2], p[3]) {
		case (0x7F, 0xFE, 0x80, 0x01): return p
		case (0xFE, 0x7F, 0x01, 0x80): return stride(from: 0, to: p.count - 1, by: 2).flatMap { [p[$0 + 1], p[$0]] }
		case (0x1F, 0xFF, 0xE8, 0x00), (0xFF, 0x1F, 0x00, 0xE8):
			let swapped = p[0] == 0xFF
			var out: [UInt8] = []
			var acc = 0, have = 0
			for i in stride(from: 0, to: p.count - 1, by: 2) {
				let word = swapped ? Int(p[i + 1]) << 8 | Int(p[i]) : Int(p[i]) << 8 | Int(p[i + 1])
				acc = acc << 14 | (word & 0x3FFF)
				have += 14
				while have >= 8 {
					out.append(UInt8((acc >> (have - 8)) & 0xFF))
					have -= 8
				}
				acc &= (1 << have) - 1
			}
			return out
		default: throw Failure.invalid
		}
	}

	// MARK: Code books

	private struct Books {
		var abits: [DTSHuffman], tmode: [DTSHuffman], scales: [DTSHuffman]
		var audio: [[DTSHuffman]]
	}

	private static let books: Books = {
		func make(_ t: [Int32]) -> DTSHuffman { DTSHuffman(t) }
		let a12 = [DTSTables.huffA12, DTSTables.huffB12, DTSTables.huffC12, DTSTables.huffD12, DTSTables.huffE12]
		let t4 = [DTSTables.huffA4, DTSTables.huffB4, DTSTables.huffC4, DTSTables.huffD4]
		let s129 = [DTSTables.huffSA129, DTSTables.huffSB129, DTSTables.huffSC129, DTSTables.huffSD129, DTSTables.huffSE129]
		let audio: [[[Int32]]] = [
			[DTSTables.huffA3],
			[DTSTables.huffA5, DTSTables.huffB5, DTSTables.huffC5],
			[DTSTables.huffA7, DTSTables.huffB7, DTSTables.huffC7],
			[DTSTables.huffA9, DTSTables.huffB9, DTSTables.huffC9],
			[DTSTables.huffA13, DTSTables.huffB13, DTSTables.huffC13],
			[DTSTables.huffA17, DTSTables.huffB17, DTSTables.huffC17, DTSTables.huffD17, DTSTables.huffE17, DTSTables.huffF17, DTSTables.huffG17],
			[DTSTables.huffA25, DTSTables.huffB25, DTSTables.huffC25, DTSTables.huffD25, DTSTables.huffE25, DTSTables.huffF25, DTSTables.huffG25],
			[DTSTables.huffA33, DTSTables.huffB33, DTSTables.huffC33, DTSTables.huffD33, DTSTables.huffE33, DTSTables.huffF33, DTSTables.huffG33],
			[DTSTables.huffA65, DTSTables.huffB65, DTSTables.huffC65, DTSTables.huffD65, DTSTables.huffE65, DTSTables.huffF65, DTSTables.huffG65],
			[DTSTables.huffA129, DTSTables.huffB129, DTSTables.huffC129, DTSTables.huffD129, DTSTables.huffE129, DTSTables.huffF129, DTSTables.huffG129],
		]
		return Books(abits: a12.map(make), tmode: t4.map(make), scales: s129.map(make), audio: audio.map { $0.map(make) })
	}()
}

// MARK: Which files can be decoded

nonisolated extension DTSDecoder {
	private static let verdicts = Mutex<[String: Bool]>([:])

	/// Whether the audio of a file decodes correctly: the first frames must not use ADPCM prediction.
	static func decodes(path: String) -> Bool {
		if let known = verdicts.withLock({ $0[path] }) { return known }
		let verdict = scan(path: path)
		verdicts.withLock { if $0.count > 4096 { $0.removeAll() }; $0[path] = verdict }
		return verdict
	}

	private static func scan(path: String) -> Bool {
		guard let reader = try? MediaProbe.reader(path: path), let a = reader.file.firstAudio, reader.file.tracks[a].codec == "dts",
		      let decoder = DTSDecoder(track: reader.file.tracks[a]) else { return false }
		var frames = 0
		while frames < 40, let p = try? reader.next() {
			guard p.track == a else { continue }
			guard (try? decoder.decode(p.data)) != nil else { return false }
			frames += 1
		}
		return frames > 0 && !decoder.usesPrediction
	}
}
