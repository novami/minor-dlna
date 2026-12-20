import Accelerate
import Foundation

/// Encodes AC-3 (ATSC A/52) frames from Float32 samples: up to 5.1 channels, long blocks only, no coupling.
nonisolated final class AC3Encoder {
	let sampleRate: Int
	let channels: Int
	let bitrate: Int

	private static let bitrates = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]
	private static let slowdec = [0x0F, 0x11, 0x13, 0x15], fastdec = [0x3F, 0x53, 0x67, 0x7B]
	private static let slowgain = [0x540, 0x4D8, 0x478, 0x410], dbpb = [0x000, 0x700, 0x900, 0xB00]
	private static let floors = [0x2F0, 0x2B0, 0x270, 0x230, 0x1F0, 0x170, 0x0F0, -2048]
	private static let fastgain = [0x080, 0x100, 0x180, 0x200, 0x280, 0x300, 0x380, 0x400]
	/// Bit allocation pointers by address, 7.16.
	private static let baptab = [0, 1, 1, 1, 1, 1, 2, 2, 3, 3, 3, 4, 4, 5, 5, 6, 6, 6, 6, 7, 7, 7, 7, 8, 8, 8, 8, 9, 9, 9, 9, 10, 10, 10, 10,
	                             11, 11, 11, 11, 12, 12, 12, 12, 13, 13, 13, 13, 14, 14, 14, 14, 14, 14, 14, 14, 15, 15, 15, 15, 15, 15, 15, 15, 15]
	private static let mantissaBits = [0, 0, 0, 3, 0, 4, 5, 6, 7, 8, 9, 10, 11, 12, 14, 16]
	/// First bin and width of the 50 bands, 7.12.
	private static let bndtab: [Int] = Array(0..<28) + [28, 31, 34, 37, 40, 43, 46, 49, 55, 61, 67, 73, 79, 85, 97, 109, 121, 133, 157, 181, 205, 229]
	private static let bndsz: [Int] = [Int](repeating: 1, count: 28) + [3, 3, 3, 3, 3, 3, 3, 6, 6, 6, 6, 6, 6, 12, 12, 12, 12, 24, 24, 24, 24, 24]
	/// Band of each of the 256 bins, 7.13.
	private static let masktab: [Int] = {
		var t = [Int](repeating: 0, count: 256)
		for b in 0..<50 { for k in bndtab[b]..<min(bndtab[b] + bndsz[b], 256) { t[k] = b } }
		return t
	}()

	// Fixed bit allocation parameters.
	private let sdcycod = 2, fdcycod = 1, sgaincod = 1, dbpbcod = 2, floorcod = 7, fgaincod = 4

	private let acmod: Int
	private let lfe: Bool
	private let fbw: Int // full bandwidth channels
	/// Position in the input of each coded channel: the full bandwidth ones in AC-3 order, then the LFE.
	private let source: [Int]
	private let fscod: Int
	private var delay: [[Float]]
	private var pending: [Float] = []
	private let window: [Float]
	private let dct = vDSP.DCT(count: 256, transformType: .IV)
	private var carry = 0.0
	private let nominalWords: Double
	private var chbwcod: Int
	private var lastSNR = 256

	/// nil for rates and channel counts AC-3 cannot carry.
	init?(sampleRate: Int, channels: Int, bitrate: Int) {
		guard let fs = [48_000, 44_100, 32_000].firstIndex(of: sampleRate), (1...6).contains(channels), Self.bitrates.contains(bitrate / 1000) else { return nil }
		self.sampleRate = sampleRate
		self.channels = channels
		self.bitrate = bitrate
		fscod = fs
		switch channels {
		case 1: (acmod, lfe, source) = (1, false, [0])
		case 2: (acmod, lfe, source) = (2, false, [0, 1])
		case 3: (acmod, lfe, source) = (3, false, [0, 2, 1]) // L R C -> L C R
		case 4: (acmod, lfe, source) = (6, false, [0, 1, 2, 3]) // L R Ls Rs
		case 5: (acmod, lfe, source) = (7, false, [0, 2, 1, 3, 4]) // L R C Ls Rs -> L C R Ls Rs
		default: (acmod, lfe, source) = (7, true, [0, 2, 1, 4, 5, 3]) // L R C LFE Ls Rs
		}
		fbw = [2, 1, 2, 3, 3, 4, 4, 5][acmod]
		delay = Array(repeating: [Float](repeating: 0, count: 256), count: fbw + (lfe ? 1 : 0))
		window = AC3Tables.window + AC3Tables.window.reversed()
		nominalWords = Double(bitrate) * 1536 / Double(sampleRate) / 16
		// Wider bandwidth for more bits per channel: 60 is the whole spectrum up to 23.7 kHz at 48 kHz.
		let perChannel = bitrate / 1000 / max(fbw, 1)
		chbwcod = perChannel >= 96 ? 60 : perChannel >= 64 ? 52 : perChannel >= 48 ? 45 : 36
	}

	// MARK: Input

	/// Frames for the samples given, in the channel order of the system codecs; `flush` pads the rest with silence.
	func encode(_ samples: [Float], flush: Bool = false) -> [[UInt8]] {
		pending += samples
		let frame = 1536 * channels
		if flush, !pending.isEmpty { pending += [Float](repeating: 0, count: (frame - pending.count % frame) % frame) }
		var out: [[UInt8]] = []
		while pending.count >= frame {
			var perChannel = [[Float]](repeating: [Float](repeating: 0, count: 1536), count: source.count)
			for i in 0..<1536 { for (c, from) in source.enumerated() { perChannel[c][i] = pending[i * channels + from] } }
			pending.removeFirst(frame)
			out.append(encodeFrame(perChannel))
		}
		return out
	}

	// MARK: Transform

	/// The 256 coefficients of one block: window of 512 samples (256 earlier, 256 new), fold, DCT-IV.
	private func mdct(_ ch: Int, _ new: ArraySlice<Float>) -> [Float] {
		let x = delay[ch] + Array(new)
		delay[ch] = Array(new)
		var w = [Float](repeating: 0, count: 512)
		for i in 0..<512 { w[i] = x[i] * window[i] }
		// The inverse of the unfolding of the IMDCT.
		var folded = [Float](repeating: 0, count: 256)
		for i in 0..<128 { folded[i + 128] += w[i] }
		for i in 128..<384 { folded[383 - i] -= w[i] }
		for i in 384..<512 { folded[i - 384] -= w[i] }
		guard let dct else { return folded }
		return dct.transform(folded).map { $0 * Self.scale }
	}

	private static let scale: Float = -1 / 256

	// MARK: Frame

	private struct Block {
		/// Per coded channel: the exponents and mantissas in [-1, 1) of the bins.
		var exponents: [[Int]] = []
		var mantissas: [[Float]] = []
	}

	private func encodeFrame(_ pcm: [[Float]]) -> [UInt8] {
		let coded = source.count
		var blocks = [Block](repeating: Block(), count: 6)
		for b in 0..<6 {
			for ch in 0..<coded {
				let c = mdct(ch, pcm[ch][b * 256..<b * 256 + 256])
				let end = ch < fbw ? 37 + 3 * (chbwcod + 12) : 7
				var e = [Int](repeating: 24, count: end), m = [Float](repeating: 0, count: end)
				for k in 0..<end {
					let v = abs(c[k])
					if v > 1e-8 {
						e[k] = min(max(Int((-log2(Double(v))).rounded(.up)) - 1, 0), 24)
						m[k] = max(min(c[k] * Float(1 << e[k]), 0.99999), -1)
					}
				}
				blocks[b].exponents.append(e)
				blocks[b].mantissas.append(m)
			}
		}
		// Blocks 0 to 2 and 3 to 5 share exponents, the smallest of the group: the largest values they can state.
		for group in 0..<2 {
			for ch in 0..<coded {
				var shared = blocks[group * 3].exponents[ch]
				for b in group * 3 + 1..<group * 3 + 3 { for k in shared.indices { shared[k] = min(shared[k], blocks[b].exponents[ch][k]) } }
				Self.smooth(&shared)
				for b in group * 3..<group * 3 + 3 {
					for k in shared.indices {
						// The mantissa follows the exponent that is now smaller.
						let c = blocks[b].mantissas[ch][k] / Float(1 << blocks[b].exponents[ch][k])
						blocks[b].exponents[ch][k] = shared[k]
						blocks[b].mantissas[ch][k] = max(min(c * Float(1 << shared[k]), 0.99999), -1)
					}
				}
			}
		}
		let words = frameWords()
		// The frame before is a good guess: search a window around it, and widen it when the limit lies outside.
		var low = max(lastSNR - 12, 0), high = min(lastSNR + 12, 1023)
		var best: [UInt8]?
		if low > 0, write(blocks, snr: low, words: words) == nil { low = 0 }
		if high < 1023, write(blocks, snr: high, words: words) != nil { high = 1023 }
		while low <= high {
			let mid = (low + high) / 2
			if let f = write(blocks, snr: mid, words: words) {
				best = f
				lastSNR = mid
				low = mid + 1
			} else {
				high = mid - 1
			}
		}
		return best ?? write(blocks, snr: 0, words: words, force: true) ?? []
	}

	/// Exponents of neighbours differ by at most 2, and the first is at most 15; only ever made smaller.
	private static func smooth(_ e: inout [Int]) {
		e[0] = min(e[0], 15)
		for k in 1..<e.count { e[k] = min(e[k], e[k - 1] + 2) }
		for k in stride(from: e.count - 2, through: 0, by: -1) { e[k] = min(e[k], e[k + 1] + 2) }
	}

	/// Words of the next frame; at 44.1 kHz it alternates so the average rate is right.
	private func frameWords() -> Int {
		let base = Int(nominalWords)
		if fscod == 1 {
			carry += nominalWords - Double(base)
			if carry >= 1 {
				carry -= 1
				return base + 1
			}
		}
		return base
	}

	private func frmsizecod(words: Int) -> Int {
		let i = Self.bitrates.firstIndex(of: bitrate / 1000) ?? 0
		return i * 2 + (fscod == 1 && words > Int(nominalWords) ? 1 : 0)
	}

	// MARK: Bit allocation

	private func allocate(_ exp: [Int], end: Int, snroffset: Int, lfeChannel: Bool) -> [Int] {
		let sdecay = Self.slowdec[sdcycod], fdecay = Self.fastdec[fdcycod], sgain = Self.slowgain[sgaincod]
		let dbknee = Self.dbpb[dbpbcod], floor = Self.floors[floorcod], fgain = Self.fastgain[fgaincod]
		var psd = [Int](repeating: 0, count: end)
		for k in 0..<end { psd[k] = 3072 - (exp[k] << 7) }
		func logadd(_ a: Int, _ b: Int) -> Int {
			let c = a - b
			let address = min(abs(c) >> 1, 255)
			return c >= 0 ? a + AC3Tables.latab[address] : b + AC3Tables.latab[address]
		}
		var bndpsd = [Int](repeating: 0, count: 50)
		var j = 0, k = 0, lastbin = 0
		repeat {
			lastbin = min(Self.bndtab[k] + Self.bndsz[k], end)
			bndpsd[k] = psd[j]
			j += 1
			var i = j
			while i < lastbin {
				bndpsd[k] = logadd(bndpsd[k], psd[j])
				j += 1
				i += 1
			}
			k += 1
		} while end > lastbin
		let bndend = Self.masktab[end - 1] + 1
		var excite = [Int](repeating: 0, count: 50)
		var lowcomp = 0, fastleak = 0, slowleak = 0
		func calc(_ a: Int, _ b0: Int, _ b1: Int, _ bin: Int) -> Int {
			var a = a
			if bin < 7 {
				if b0 + 256 == b1 { a = 384 } else if b0 > b1 { a = max(0, a - 64) }
			} else if bin < 20 {
				if b0 + 256 == b1 { a = 320 } else if b0 > b1 { a = max(0, a - 64) }
			} else {
				a = max(0, a - 128)
			}
			return a
		}
		var begin = 0
		lowcomp = calc(lowcomp, bndpsd[0], bndpsd[1], 0)
		excite[0] = bndpsd[0] - fgain - lowcomp
		lowcomp = calc(lowcomp, bndpsd[1], bndpsd[2], 1)
		excite[1] = bndpsd[1] - fgain - lowcomp
		begin = 7
		for bin in 2..<7 {
			if bndend != 7 || bin != 6 { lowcomp = calc(lowcomp, bndpsd[bin], bndpsd[bin + 1], bin) }
			fastleak = bndpsd[bin] - fgain
			slowleak = bndpsd[bin] - sgain
			excite[bin] = fastleak - lowcomp
			if bndend != 7 || bin != 6, bndpsd[bin] <= bndpsd[bin + 1] {
				begin = bin + 1
				break
			}
		}
		if begin < min(bndend, 22) {
			for bin in begin..<min(bndend, 22) {
				if bndend != 7 || bin != 6 { lowcomp = calc(lowcomp, bndpsd[bin], bndpsd[bin + 1], bin) }
				fastleak -= fdecay
				fastleak = max(fastleak, bndpsd[bin] - fgain)
				slowleak -= sdecay
				slowleak = max(slowleak, bndpsd[bin] - sgain)
				excite[bin] = max(fastleak - lowcomp, slowleak)
			}
		}
		if bndend > 22 {
			for bin in 22..<bndend {
				fastleak -= fdecay
				fastleak = max(fastleak, bndpsd[bin] - fgain)
				slowleak -= sdecay
				slowleak = max(slowleak, bndpsd[bin] - sgain)
				excite[bin] = max(fastleak, slowleak)
			}
		}
		var mask = [Int](repeating: 0, count: 50)
		for bin in 0..<bndend {
			if bndpsd[bin] < dbknee { excite[bin] += (dbknee - bndpsd[bin]) >> 2 }
			mask[bin] = max(excite[bin], AC3Tables.hth[fscod][bin])
		}
		var bap = [Int](repeating: 0, count: end)
		var i = 0
		j = 0
		repeat {
			lastbin = min(Self.bndtab[j] + Self.bndsz[j], end)
			mask[j] -= snroffset
			mask[j] -= floor
			if mask[j] < 0 { mask[j] = 0 }
			mask[j] &= 0x1FE0
			mask[j] += floor
			while i < lastbin {
				bap[i] = Self.baptab[min(63, max(0, (psd[i] - mask[j]) >> 5))]
				i += 1
			}
			j += 1
		} while end > lastbin
		return bap
	}

	// MARK: Bitstream

	private struct BitWriter {
		var bytes: [UInt8] = []
		var count = 0
		private var acc: UInt64 = 0
		private var accBits = 0

		mutating func put(_ value: Int, _ n: Int) {
			guard n > 0 else { return }
			acc = acc << UInt64(n) | UInt64(value) & (1 << UInt64(n) - 1)
			accBits += n
			count += n
			while accBits >= 8 {
				bytes.append(UInt8(truncatingIfNeeded: acc >> UInt64(accBits - 8)))
				accBits -= 8
			}
			acc &= (1 << UInt64(accBits)) - 1
		}

		/// The bytes written so far, the last one padded with zero bits.
		var padded: [UInt8] { accBits > 0 ? bytes + [UInt8(truncatingIfNeeded: acc << UInt64(8 - accBits))] : bytes }
	}

	/// One frame at a signal-to-noise offset, nil when it does not fit the words of the frame.
	private func write(_ blocks: [Block], snr: Int, words: Int, force: Bool = false) -> [UInt8]? {
		var w = BitWriter()
		w.put(0x0B77, 16)
		w.put(0, 16) // crc1
		w.put(fscod, 2)
		w.put(frmsizecod(words: words), 6)
		w.put(8, 5) // bsid
		w.put(0, 3) // bsmod
		w.put(acmod, 3)
		if acmod & 1 != 0, acmod != 1 { w.put(0, 2) } // cmixlev: -3 dB
		if acmod & 4 != 0 { w.put(0, 2) } // surmixlev: -3 dB
		if acmod == 2 { w.put(0, 2) } // dsurmod
		w.put(lfe ? 1 : 0, 1)
		w.put(31, 5) // dialnorm
		w.put(0, 1) // compre
		w.put(0, 1) // langcode
		w.put(0, 1) // audprodie
		w.put(0, 1) // copyrightb
		w.put(1, 1) // origbs
		w.put(0, 3) // timecod1e, timecod2e, addbsie

		let csnroffst = snr >> 4, fsnroffst = snr & 15
		let snroffset = snr == 0 ? 0 : (((csnroffst - 15) << 4) + fsnroffst) << 2
		let coded = source.count
		// Blocks of a group share exponents and so their allocation.
		var allocations = [[[Int]]](repeating: [], count: 2)
		for g in 0..<2 {
			for ch in 0..<coded {
				let exp = blocks[g * 3].exponents[ch]
				allocations[g].append(snr == 0 ? [Int](repeating: 0, count: exp.count) : allocate(exp, end: exp.count, snroffset: snroffset, lfeChannel: ch >= fbw))
			}
		}
		for b in 0..<6 {
			let block = blocks[b]
			let fresh = b % 3 == 0
			for _ in 0..<fbw { w.put(0, 1) } // blksw
			for _ in 0..<fbw { w.put(1, 1) } // dithflag
			w.put(0, 1) // dynrnge
			if b == 0 {
				w.put(1, 1) // cplstre
				w.put(0, 1) // cplinu
			} else {
				w.put(0, 1)
			}
			if acmod == 2 {
				w.put(b == 0 ? 1 : 0, 1) // rematstr
				if b == 0 { w.put(0, 4) }
			}
			for _ in 0..<fbw { w.put(fresh ? 1 : 0, 2) } // chexpstr: D15 or reuse
			if lfe { w.put(fresh ? 1 : 0, 1) }
			if fresh {
				for _ in 0..<fbw { w.put(chbwcod, 6) }
				for ch in 0..<coded {
					let e = block.exponents[ch]
					w.put(min(e[0], 15), 4)
					for g in 0..<(e.count - 1) / 3 {
						let k = 1 + 3 * g
						let m1 = e[k] - e[k - 1] + 2, m2 = e[k + 1] - e[k] + 2, m3 = e[k + 2] - e[k + 1] + 2
						w.put(25 * m1 + 5 * m2 + m3, 7)
					}
					if ch < fbw { w.put(0, 2) } // gainrng
				}
			}
			if b == 0 {
				w.put(1, 1) // baie
				for (v, n) in [(sdcycod, 2), (fdcycod, 2), (sgaincod, 2), (dbpbcod, 2), (floorcod, 3)] { w.put(v, n) }
				w.put(1, 1) // snroffste
				w.put(csnroffst, 6)
				for _ in 0..<coded {
					w.put(fsnroffst, 4)
					w.put(fgaincod, 3)
				}
			} else {
				w.put(0, 1)
				w.put(0, 1)
			}
			w.put(0, 1) // deltbaie
			w.put(0, 1) // skiple
			writeMantissas(block, allocations[b / 3], into: &w)
			if !force, w.count > words * 16 - 18 { return nil }
		}
		guard w.count <= words * 16 - 18 else { return force ? finish(w, words: words) : nil }
		return finish(w, words: words)
	}

	private func finish(_ writer: BitWriter, words: Int) -> [UInt8] {
		var w = writer
		let total = words * 16
		while w.count < total - 18 { w.put(0, min(total - 18 - w.count, 16)) }
		w.put(0, 1) // auxdatae
		w.put(0, 1) // crcrsv
		w.put(0, 16) // crc2
		var f = Array(w.padded.prefix(words * 2))
		// crc1 is chosen so that the first 5/8 of the frame leave a zero remainder.
		let w58 = (words >> 1) + (words >> 3)
		let region = Array(f[2..<w58 * 2])
		let base = Self.crc(region)
		var columns: [Int] = []
		for i in 0..<16 {
			var r = region
			r[0] = UInt8((1 << i) >> 8 & 0xFF)
			r[1] = UInt8((1 << i) & 0xFF)
			columns.append(Self.crc(r) ^ base)
		}
		let c = Self.solve(columns: columns, target: base)
		f[2] = UInt8(c >> 8)
		f[3] = UInt8(c & 0xFF)
		// crc2: the remainder of everything after the sync word, followed by sixteen zero bits.
		let tail = Self.crc(Array(f[2..<f.count - 2]))
		f[f.count - 2] = UInt8(tail >> 8)
		f[f.count - 1] = UInt8(tail & 0xFF)
		return f
	}

	private static let crcTable: [Int] = (0..<256).map { i in
		var r = i << 8
		for _ in 0..<8 { r = r & 0x8000 != 0 ? (r << 1) ^ 0x8005 : r << 1 }
		return r & 0xFFFF
	}

	/// Remainder of the bytes as a polynomial times x^16 divided by x^16 + x^15 + x^2 + 1; zero for data that carries its own check.
	private static func crc(_ data: [UInt8]) -> Int {
		var reg = 0
		for byte in data { reg = (reg << 8 & 0xFFFF) ^ crcTable[(reg >> 8) ^ Int(byte)] }
		return reg
	}

	/// The 16-bit value whose columns (the effect of each bit) add up to the target.
	private static func solve(columns: [Int], target: Int) -> Int {
		var rows = columns.enumerated().map { (value: $0.element, combo: 1 << $0.offset) }
		var result = 0
		var t = target
		for bit in stride(from: 15, through: 0, by: -1) {
			guard let pivot = rows.firstIndex(where: { $0.value >> bit & 1 == 1 }) else { continue }
			let p = rows.remove(at: pivot)
			for i in rows.indices where rows[i].value >> bit & 1 == 1 {
				rows[i].value ^= p.value
				rows[i].combo ^= p.combo
			}
			if t >> bit & 1 == 1 {
				t ^= p.value
				result ^= p.combo
			}
		}
		return result
	}

	// MARK: Mantissas

	private func writeMantissas(_ block: Block, _ allocation: [[Int]], into w: inout BitWriter) {
		// Entries in bit stream order: the full bandwidth channels, then the LFE channel.
		var entries: [(bap: Int, value: Float)] = []
		for ch in 0..<source.count {
			let baps = allocation[ch]
			for k in 0..<baps.count { entries.append((baps[k], block.mantissas[ch][k])) }
		}
		var skipped = [0, 0, 0, 0, 0, 0]
		for (i, e) in entries.enumerated() where e.bap > 0 {
			switch e.bap {
			case 1, 2, 4:
				if skipped[e.bap] > 0 {
					skipped[e.bap] -= 1
					continue
				}
				let levels = [0, 3, 5, 0, 11][e.bap], size = [0, 3, 3, 0, 2][e.bap]
				var codes: [Int] = []
				var j = i
				while codes.count < size, j < entries.count {
					if entries[j].bap == e.bap, codes.isEmpty || j > i { codes.append(Self.level(entries[j].value, levels)) }
					j += 1
				}
				skipped[e.bap] = codes.count - 1
				while codes.count < size { codes.append(levels / 2) }
				switch e.bap {
				case 1: w.put(9 * codes[0] + 3 * codes[1] + codes[2], 5)
				case 2: w.put(25 * codes[0] + 5 * codes[1] + codes[2], 7)
				default: w.put(11 * codes[0] + codes[1], 7)
				}
			case 3: w.put(Self.level(e.value, 7), 3)
			case 5: w.put(Self.level(e.value, 15), 4)
			default:
				let bits = Self.mantissaBits[e.bap]
				let q = min(max(Int((e.value * Float(1 << (bits - 1))).rounded()), -(1 << (bits - 1))), (1 << (bits - 1)) - 1)
				w.put(q & ((1 << bits) - 1), bits)
			}
		}
	}

	/// Index of the symmetric quantizer level nearest to a mantissa in [-1, 1).
	private static func level(_ m: Float, _ levels: Int) -> Int {
		min(max(Int(((m + 1) * Float(levels) / 2).rounded(.down)), 0), levels - 1)
	}
}
