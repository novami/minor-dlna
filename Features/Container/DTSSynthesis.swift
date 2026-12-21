import Foundation

/// The synthesis side of DTS decoding (ETSI TS 102 114 C.2.5 and C.2.6): the 32 band filter bank that turns subband samples into PCM
/// and the interpolation of the low frequency effects channel.
nonisolated struct DTSFilterBank {
	private static let cosMod: [Double] = {
		var c: [Double] = []
		for k in 0..<16 { for i in 0..<16 { c.append(cos(Double((2 * i + 1) * (2 * k + 1)) * Double.pi / 64)) } }
		for k in 0..<16 { for i in 0..<16 { c.append(cos(Double(i * (2 * k + 1)) * Double.pi / 32)) } }
		for k in 0..<16 { c.append(0.25 / (2 * cos(Double(2 * k + 1) * Double.pi / 128))) }
		for k in 0..<16 { c.append(-0.25 / (2 * sin(Double(2 * k + 1) * Double.pi / 128))) }
		return c
	}()

	private var x = [Double](repeating: 0, count: 512)
	private var z = [Double](repeating: 0, count: 64)

	/// 32 PCM samples from one sample of each of the first `active` subbands.
	mutating func synthesize(_ subbands: [Double], active: Int, perfect: Bool, into out: inout [Double]) {
		let coeff = perfect ? DTSTables.filterPerfect : DTSTables.filterNonPerfect
		let cos = Self.cosMod
		var xin = [Double](repeating: 0, count: 32)
		for i in 0..<min(active, 32) { xin[i] = subbands[i] }
		var sum = [Double](repeating: 0, count: 16), diff = [Double](repeating: 0, count: 16)
		for k in 0..<16 {
			var a = 0.0, b = 0.0
			for i in 0..<16 {
				a += (xin[2 * i] + xin[2 * i + 1]) * cos[k * 16 + i]
				b += (i > 0 ? xin[2 * i] + xin[2 * i - 1] : xin[0]) * cos[256 + k * 16 + i]
			}
			sum[k] = a + b
			diff[k] = a - b
		}
		for k in 0..<16 {
			x[k] = cos[512 + k] * sum[k]
			x[31 - k] = cos[528 + k] * diff[k]
		}
		for i in 0..<32 {
			let k = 31 - i
			var j = 0
			while j < 512 {
				z[i] += coeff[i + j] * (x[i + j] - x[j + k])
				z[32 + i] += coeff[32 + i + j] * (-x[i + j] - x[j + k])
				j += 64
			}
		}
		out += z[0..<32]
		for i in stride(from: 511, through: 32, by: -1) { x[i] = x[i - 32] }
		for i in 0..<32 {
			z[i] = z[i + 32]
			z[i + 32] = 0
		}
	}
}

/// Interpolation of the decimated LFE samples to the sample rate of the core.
nonisolated struct DTSLFE {
	private var history: [Double] = []

	/// `factor` is 128 or 64; the samples of one subframe give `factor` output samples each.
	mutating func interpolate(_ samples: [Double], factor: Int) -> [Double] {
		let taps = 512 / factor
		let coeff = factor == 128 ? DTSTables.lfe128 : DTSTables.lfe64
		if history.count != taps - 1 { history = [Double](repeating: 0, count: taps - 1) }
		let all = history + samples
		var out: [Double] = []
		out.reserveCapacity(samples.count * factor)
		for n in 0..<samples.count {
			let at = n + taps - 1
			for k in 0..<factor {
				var t = 0.0
				for j in 0..<taps { t += all[at - j] * coeff[k + j * factor] }
				out.append(t)
			}
		}
		history = Array(all.suffix(taps - 1))
		return out
	}
}
