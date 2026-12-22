import Foundation

/// Encodes FLAC: blocks of 4096 samples, stereo decorrelation, fixed and LPC predictors with Rice coded residuals.
nonisolated final class FlacEncoder {
	let sampleRate: Int
	let channels: Int
	let bitsPerSample: Int
	private let blockSize = 4096
	private var pending: [Float] = []
	private var frameNumber = 0

	/// nil for formats FLAC cannot carry.
	init?(sampleRate: Int, channels: Int, bitsPerSample: Int) {
		guard (1...8).contains(channels), [16, 24].contains(bitsPerSample), (1...655_350).contains(sampleRate) else { return nil }
		self.sampleRate = sampleRate
		self.channels = channels
		self.bitsPerSample = bitsPerSample
	}

	/// "fLaC" and the STREAMINFO block (the length of the stream and the MD5 of its audio are not known when streaming).
	var header: [UInt8] {
		var w = FlacBitWriter()
		w.put(Array("fLaC".utf8).reduce(0) { $0 << 8 | Int($1) }, 32)
		w.put(0x80, 8) // last metadata block, type STREAMINFO
		w.put(34, 24)
		w.put(blockSize, 16)
		w.put(blockSize, 16)
		w.put(0, 24)
		w.put(0, 24)
		w.put(sampleRate, 20)
		w.put(channels - 1, 3)
		w.put(bitsPerSample - 1, 5)
		w.put(0, 36)
		w.put(0, 32)
		w.put(0, 32)
		w.put(0, 32)
		w.put(0, 32)
		return w.bytes
	}

	/// Frames for the samples given, in the channel order of the system codecs; `flush` encodes the shorter last block.
	func encode(_ samples: [Float], flush: Bool = false) -> [[UInt8]] {
		pending += samples
		var out: [[UInt8]] = []
		while pending.count >= blockSize * channels || (flush && !pending.isEmpty) {
			let n = min(blockSize, pending.count / channels)
			guard n > 0 else { break }
			out.append(frame(Array(pending[0..<n * channels]), n))
			pending.removeFirst(n * channels)
		}
		return out
	}

	// MARK: Frame

	private func frame(_ interleaved: [Float], _ n: Int) -> [UInt8] {
		let scale = Float(1 << (bitsPerSample - 1))
		let limit = (1 << (bitsPerSample - 1)) - 1
		// The channels in FLAC order.
		let order: [Int]
		switch channels {
		case 7: order = [0, 1, 2, 3, 6, 4, 5]
		case 8: order = [0, 1, 2, 3, 6, 7, 4, 5]
		default: order = Array(0..<channels)
		}
		var data = [[Int]](repeating: [Int](repeating: 0, count: n), count: channels)
		for (c, from) in order.enumerated() {
			for i in 0..<n {
				// Decoders can give infinities and NaN for damaged data, which Int does not take.
				let v = (interleaved[i * channels + from] * scale).rounded()
				data[c][i] = v.isNaN ? 0 : Int(max(min(v, Float(limit)), Float(-limit - 1)))
			}
		}
		var assignment = channels - 1
		var subframes = data.map { (samples: $0, extra: 0) }
		if channels == 2 {
			let left = data[0], right = data[1]
			let mid = (0..<n).map { (left[$0] + right[$0]) >> 1 }, side = (0..<n).map { left[$0] - right[$0] }
			let candidates: [(Int, [[Int]])] = [(1, [left, right]), (8, [left, side]), (9, [side, right]), (10, [mid, side])]
			let costs = candidates.map { c in c.1.reduce(0) { $0 + estimate($1) } }
			if let best = costs.indices.min(by: { costs[$0] < costs[$1] }), best > 0 {
				assignment = candidates[best].0
				let parts = candidates[best].1
				subframes = [(parts[0], assignment == 9 ? 1 : 0), (parts[1], assignment == 8 || assignment == 10 ? 1 : 0)]
			}
		}
		var w = FlacBitWriter()
		w.put(0x3FFE, 14)
		w.put(0, 2)
		let blockCode = n == blockSize ? 12 : (n - 1 < 256 ? 6 : 7)
		w.put(blockCode, 4)
		let rates = [88_200: 1, 176_400: 2, 192_000: 3, 8000: 4, 16_000: 5, 22_050: 6, 24_000: 7, 32_000: 8, 44_100: 9, 48_000: 10, 96_000: 11]
		w.put(rates[sampleRate] ?? 0, 4)
		w.put(assignment, 4)
		w.put(bitsPerSample == 16 ? 4 : 6, 3)
		w.put(0, 1)
		w.putUTF8(frameNumber)
		if blockCode == 6 { w.put(n - 1, 8) } else if blockCode == 7 { w.put(n - 1, 16) }
		w.put(Self.crc8(w.bytes), 8)
		for sub in subframes { subframe(sub.samples, depth: bitsPerSample + sub.extra, &w) }
		w.align()
		w.put(Self.crc16(w.bytes), 16)
		frameNumber += 1
		return w.bytes
	}

	// MARK: Subframes

	private struct Candidate {
		var bits: Int
		var write: (inout FlacBitWriter) -> Void
	}

	/// Rough size in bits of the best predictor, to choose the stereo mode.
	private func estimate(_ x: [Int]) -> Int {
		var best = Int.max
		for order in 0...2 {
			let r = Self.fixedResidual(x, order)
			best = min(best, r.dropFirst(order).reduce(0) { $0 + abs($1) })
		}
		return best
	}

	private func subframe(_ x: [Int], depth: Int, _ w: inout FlacBitWriter) {
		if x.allSatisfy({ $0 == x[0] }) {
			w.put(0, 8)
			w.put(x[0] & ((1 << depth) - 1), depth)
			return
		}
		var best = Candidate(bits: 8 + x.count * depth) { w in
			w.put(1 << 1, 8)
			for v in x { w.put(v & ((1 << depth) - 1), depth) }
		}
		for order in 0...4 where order < x.count {
			let r = Self.fixedResidual(x, order)
			let (bits, write) = riceSize(Array(r.dropFirst(order)), warmup: order)
			let total = 8 + order * depth + bits
			if total < best.bits {
				best = Candidate(bits: total) { w in
					w.put((8 + order) << 1, 8)
					for i in 0..<order { w.put(x[i] & ((1 << depth) - 1), depth) }
					write(&w)
				}
			}
		}
		if x.count > 32, let lpc = Self.lpc(x, maxOrder: 8, depth: depth) {
			let r = Self.lpcResidual(x, lpc.coefficients, shift: lpc.shift)
			let order = lpc.coefficients.count
			let (bits, write) = riceSize(Array(r.dropFirst(order)), warmup: order)
			let total = 8 + order * depth + 9 + order * lpc.precision + bits
			if total < best.bits {
				best = Candidate(bits: total) { w in
					w.put((32 + order - 1) << 1, 8)
					for i in 0..<order { w.put(x[i] & ((1 << depth) - 1), depth) }
					w.put(lpc.precision - 1, 4)
					w.put(lpc.shift & 31, 5)
					for c in lpc.coefficients { w.put(c & ((1 << lpc.precision) - 1), lpc.precision) }
					write(&w)
				}
			}
		}
		best.write(&w)
	}

	private static func fixedResidual(_ x: [Int], _ order: Int) -> [Int] {
		var r = x
		guard order > 0 else { return r }
		for i in order..<x.count {
			let a = x[i - 1], b = order > 1 ? x[i - 2] : 0, c = order > 2 ? x[i - 3] : 0, d = order > 3 ? x[i - 4] : 0
			switch order {
			case 0: r[i] = x[i]
			case 1: r[i] = x[i] - a
			case 2: r[i] = x[i] - 2 * a + b
			case 3: r[i] = x[i] - 3 * a + 3 * b - c
			default: r[i] = x[i] - 4 * a + 6 * b - 4 * c + d
			}
		}
		return r
	}

	private static func lpcResidual(_ x: [Int], _ c: [Int], shift: Int) -> [Int] {
		var r = x
		for i in c.count..<x.count {
			var sum = 0
			for j in 0..<c.count { sum += c[j] * x[i - 1 - j] }
			r[i] = x[i] - (sum >> shift)
		}
		return r
	}

	/// Quantized predictor coefficients from autocorrelation and the Levinson-Durbin recursion.
	private static func lpc(_ x: [Int], maxOrder: Int, depth: Int) -> (coefficients: [Int], shift: Int, precision: Int)? {
		let n = x.count
		let w = (0..<n).map { Double(x[$0]) * (0.5 - 0.5 * cos(2 * Double.pi * (Double($0) + 0.5) / Double(n))) }
		var ac = [Double](repeating: 0, count: maxOrder + 1)
		for lag in 0...maxOrder { for i in lag..<n { ac[lag] += w[i] * w[i - lag] } }
		guard ac[0] > 0 else { return nil }
		ac[0] *= 1 + 1e-9
		var a = [Double](repeating: 0, count: maxOrder + 1)
		var err = ac[0]
		var solutions: [[Double]] = []
		for i in 1...maxOrder {
			var acc = ac[i]
			for j in 1..<i { acc -= a[j] * ac[i - j] }
			let k = acc / err
			var next = a
			next[i] = k
			for j in 1..<i { next[j] = a[j] - k * a[i - j] }
			a = next
			err *= 1 - k * k
			if err <= 0 { break }
			solutions.append(Array(a[1...i]))
		}
		// The order with the least predicted error that is worth its coefficients: take the highest below a limit.
		guard let coefficients = solutions.last else { return nil }
		let precision = depth > 16 ? 15 : 12
		let peak = coefficients.map(abs).max() ?? 1
		var shift = min(precision - 1 - Int(max(log2(max(peak, 1e-9)), 0).rounded(.up)), 15)
		shift = max(shift, 0)
		var quantized: [Int] = []
		var carry = 0.0
		for c in coefficients {
			let v = c * Double(1 << shift) + carry
			let q = max(min(Int(v.rounded()), (1 << (precision - 1)) - 1), -(1 << (precision - 1)))
			carry = v - Double(q)
			quantized.append(q)
		}
		return (quantized, shift, precision)
	}

	/// Bits of the residual coded with the best partitioning, and the function that writes it.
	private func riceSize(_ r: [Int], warmup: Int) -> (Int, (inout FlacBitWriter) -> Void) {
		let n = r.count + warmup
		var best: (bits: Int, order: Int, params: [Int])?
		for order in 0...6 where n % (1 << order) == 0 && n >> order > warmup {
			let parts = 1 << order
			var total = 6, params: [Int] = []
			var start = 0
			for p in 0..<parts {
				let count = (n >> order) - (p == 0 ? warmup : 0)
				let slice = r[start..<start + count]
				start += count
				var bestK = 0, bestBits = Int.max
				let sum = slice.reduce(0) { $0 + ($1 < 0 ? -2 * $1 - 1 : 2 * $1) }
				for k in 0..<15 {
					let bits = count * (k + 1) + (sum >> k)
					if bits < bestBits { (bestK, bestBits) = (k, bits) }
				}
				params.append(bestK)
				total += 4 + bestBits
			}
			if best == nil || total < best?.bits ?? 0 { best = (total, order, params) }
		}
		guard let b = best else {
			// One partition without a good parameter list, a fallback for odd sizes.
			let bits = 6 + 4 + r.reduce(0) { $0 + ($1 < 0 ? -2 * $1 - 1 : 2 * $1) + 1 }
			return (bits, { w in
				w.put(0, 2)
				w.put(0, 4)
				w.put(0, 4)
				for v in r {
					let u = v < 0 ? -2 * v - 1 : 2 * v
					w.put(0, u)
					w.put(1, 1)
				}
			})
		}
		return (b.bits, { w in
			w.put(0, 2)
			w.put(b.order, 4)
			var start = 0
			for p in 0..<(1 << b.order) {
				let count = (n >> b.order) - (p == 0 ? warmup : 0)
				let k = b.params[p]
				w.put(k, 4)
				for v in r[start..<start + count] {
					let u = v < 0 ? -2 * v - 1 : 2 * v
					w.putUnary(u >> k)
					w.put(u & ((1 << k) - 1), k)
				}
				start += count
			}
		})
	}

	// MARK: Checks

	private static func crc8(_ b: [UInt8]) -> Int {
		var reg = 0
		for byte in b {
			reg ^= Int(byte)
			for _ in 0..<8 { reg = reg & 0x80 != 0 ? (reg << 1 ^ 0x07) & 0xFF : reg << 1 & 0xFF }
		}
		return reg
	}

	static func crc16(_ b: [UInt8]) -> Int {
		var reg = 0
		for byte in b {
			reg ^= Int(byte) << 8
			for _ in 0..<8 { reg = reg & 0x8000 != 0 ? (reg << 1 ^ 0x8005) & 0xFFFF : reg << 1 & 0xFFFF }
		}
		return reg
	}
}

nonisolated struct FlacBitWriter {
	private(set) var bytes: [UInt8] = []
	private var acc = 0
	private var accBits = 0

	mutating func put(_ value: Int, _ n: Int) {
		var left = n
		while left > 0 {
			let take = min(left, 32)
			let part = value >> (left - take) & ((1 << take) - 1)
			acc = acc << take | part
			accBits += take
			left -= take
			while accBits >= 8 {
				bytes.append(UInt8(truncatingIfNeeded: acc >> (accBits - 8)))
				accBits -= 8
			}
			acc &= (1 << accBits) - 1
		}
	}

	mutating func putUnary(_ n: Int) {
		var left = n
		while left >= 32 {
			put(0, 32)
			left -= 32
		}
		put(1, left + 1)
	}

	mutating func align() { if accBits > 0 { put(0, 8 - accBits) } }

	/// The UTF-8 style number of a frame header.
	mutating func putUTF8(_ v: Int) {
		if v < 0x80 { return put(v, 8) }
		var extra = 1
		while v >= 1 << (5 * extra + 6), extra < 6 { extra += 1 }
		put((0xFF00 >> (extra + 1)) & 0xFF | v >> (6 * extra), 8)
		for i in stride(from: extra - 1, through: 0, by: -1) { put(0x80 | v >> (6 * i) & 0x3F, 8) }
	}
}
