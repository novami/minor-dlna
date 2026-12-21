import Foundation

nonisolated extension MPEG4Decoder {
	// MARK: Vectors

	func setVector(_ index: Int, block: Int, _ x: Int, _ y: Int) {
		for b in (block < 0 ? Array(0..<4) : [block]) {
			state.mv[index * 8 + b * 2] = Int32(x)
			state.mv[index * 8 + b * 2 + 1] = Int32(y)
		}
	}

	func setVectors(_ index: Int, _ x: Int, _ y: Int, all: Bool) { setVector(index, block: -1, x, y) }

	/// The vector of a luma block of the current picture, nil outside the picture or the video packet.
	private func vector(_ bx: Int, _ by: Int, own: Int) -> (Int, Int)? {
		guard bx >= 0, by >= 0, bx < 2 * layer.mbWidth, by < 2 * layer.mbHeight else { return nil }
		let owner = (by >> 1) * layer.mbWidth + (bx >> 1)
		guard owner == own || state.packet[owner] == state.packet[own] else { return nil }
		let k = owner * 8 + ((by & 1) * 2 + (bx & 1)) * 2
		return (Int(state.mv[k]), Int(state.mv[k + 1]))
	}

	/// The predicted vector of a block: the median of the vectors of the neighbours (ISO/IEC 14496-2 clause 7.6.5).
	func predictVector(_ mx: Int, _ my: Int, block: Int, forward: Bool) -> (Int, Int) {
		let own = my * layer.mbWidth + mx
		let bx = 2 * mx + (block & 1), by = 2 * my + (block >> 1)
		let a = vector(bx - 1, by, own: own), b = vector(bx, by - 1, own: own)
		let cOffset = [2, 1, 1, -1][block]
		let c = vector(bx + cOffset, by - 1, own: own)
		if block < 2, b == nil { // first row of the packet: only the left neighbour counts
			return a ?? (0, 0)
		}
		let (ax, ay) = a ?? (0, 0), (bbx, bby) = b ?? (0, 0), (cx, cy) = c ?? (0, 0)
		return (Self.median(ax, bbx, cx), Self.median(ay, bby, cy))
	}

	static func median(_ a: Int, _ b: Int, _ c: Int) -> Int { max(min(a, b), min(max(a, b), c)) }

	func readVectorComponent(fcode: Int, pred: Int) throws -> Int {
		guard let row = Self.mvd.read(&bits) else { throw Failure.invalid }
		let code = Self.mvd.value(row, 2)
		var diff = 0
		if code != 0 {
			let size = fcode - 1
			let residual = size > 0 ? bits.read(size) : 0
			diff = ((abs(code) - 1) << size) + residual + 1
			if code < 0 { diff = -diff }
		}
		let scale = 1 << (fcode - 1)
		let low = -32 * scale, high = 32 * scale - 1, range = 64 * scale
		var v = pred + diff
		if v < low { v += range } else if v > high { v -= range }
		return v
	}

	// MARK: Prediction

	/// Writes the motion compensated prediction of a macroblock into the current picture.
	func predictInter(_ mx: Int, _ my: Int, mvs: [(Int, Int)], fourVectors: Bool) {
		guard let reference = future, let pic = current else { return }
		predict(from: reference, into: pic, mx, my, mvs: mvs, fourVectors: fourVectors)
	}

	func predict(from ref: MPEG4Picture, into pic: MPEG4Picture, _ mx: Int, _ my: Int, mvs: [(Int, Int)], fourVectors: Bool, average: Bool = false) {
		let w = pic.width, h = pic.height
		let rnd = header.rounding
		let quarter = layer.quarterSample
		// Chroma works on half samples: quarter sample vectors are halved first.
		func half(_ v: Int) -> Int { quarter ? v / 2 : v }
		if fourVectors {
			for b in 0..<4 {
				Self.compensate(ref.y, w, h, &pic.y, Prediction(x: mx * 16 + (b & 1) * 8, y: my * 16 + (b >> 1) * 8, size: 8, vx: mvs[b].0, vy: mvs[b].1, rounding: rnd, average: average, quarter: quarter))
			}
			var sx = 0, sy = 0
			for v in mvs { sx += half(v.0); sy += half(v.1) }
			let cx = Self.chromaSum(sx), cy = Self.chromaSum(sy)
			Self.compensate(ref.u, w / 2, h / 2, &pic.u, Prediction(x: mx * 8, y: my * 8, size: 8, vx: cx, vy: cy, rounding: rnd, average: average))
			Self.compensate(ref.v, w / 2, h / 2, &pic.v, Prediction(x: mx * 8, y: my * 8, size: 8, vx: cx, vy: cy, rounding: rnd, average: average))
		} else {
			let (vx, vy) = mvs[0]
			Self.compensate(ref.y, w, h, &pic.y, Prediction(x: mx * 16, y: my * 16, size: 16, vx: vx, vy: vy, rounding: rnd, average: average, quarter: quarter))
			let hx = half(vx), hy = half(vy)
			let cx = (hx >> 1) | (hx & 1), cy = (hy >> 1) | (hy & 1)
			Self.compensate(ref.u, w / 2, h / 2, &pic.u, Prediction(x: mx * 8, y: my * 8, size: 8, vx: cx, vy: cy, rounding: rnd, average: average))
			Self.compensate(ref.v, w / 2, h / 2, &pic.v, Prediction(x: mx * 8, y: my * 8, size: 8, vx: cx, vy: cy, rounding: rnd, average: average))
		}
	}

	/// Chroma vector component from the sum of the four luma components (Table 7-10 of the specification).
	private static func chromaSum(_ s: Int) -> Int {
		let table = [0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 2, 2]
		let a = abs(s)
		let v = (a >> 4) * 2 + table[a & 15]
		return s < 0 ? -v : v
	}

	/// One block to predict: where it lies, its vector in half or quarter samples, and how to round and combine.
	struct Prediction {
		var x: Int, y: Int, size: Int
		var vx: Int, vy: Int
		var rounding: Int
		var average = false
		var quarter = false
	}

	/// A block of the reference displaced by a vector in half samples, with the rounding of the picture;
	/// `average` blends it with what is already in the destination (the second prediction of a B macroblock).
	static func compensate(_ ref: [UInt8], _ width: Int, _ height: Int, _ dst: inout [UInt8], _ p: Prediction) {
		if p.quarter { return quarterSample(ref, width, height, &dst, p) }
		let (x, y, size, vx, vy, rounding) = (p.x, p.y, p.size, p.vx, p.vy, p.rounding)
		let ix = x + (vx >> 1), iy = y + (vy >> 1), fx = vx & 1, fy = vy & 1
		var source = ref
		var stride = width
		var base = iy * width + ix
		if ix < 0 || iy < 0 || ix + size + fx > width || iy + size + fy > height {
			// Near or beyond the edge: the samples outside are those of the edge.
			let n = size + 1
			source = [UInt8](repeating: 0, count: n * n)
			for r in 0..<n {
				let row = min(max(iy + r, 0), height - 1) * width
				for c in 0..<n { source[r * n + c] = ref[row + min(max(ix + c, 0), width - 1)] }
			}
			stride = n
			base = 0
		}
		let bias = 1 - rounding
		source.withUnsafeBufferPointer { s in
			dst.withUnsafeMutableBufferPointer { d in
				for r in 0..<size {
					let from = base + r * stride, to = (y + r) * width + x
					for c in 0..<size {
						var v: Int
						switch (fx, fy) {
						case (0, 0): v = Int(s[from + c])
						case (1, 0): v = (Int(s[from + c]) + Int(s[from + c + 1]) + bias) >> 1
						case (0, 1): v = (Int(s[from + c]) + Int(s[from + c + stride]) + bias) >> 1
						default: v = (Int(s[from + c]) + Int(s[from + c + 1]) + Int(s[from + c + stride]) + Int(s[from + c + stride + 1]) + 1 + bias) >> 2
						}
						if p.average { v = (Int(d[to + c]) + v + 1) >> 1 }
						d[to + c] = UInt8(truncatingIfNeeded: v)
					}
				}
			}
		}
	}

	// MARK: Quarter sample

	/// Quarter sample prediction: half samples by an eight tap filter that mirrors at the edges of the block, quarter samples
	/// by averaging the nearest samples of the half sample grid.
	private static func quarterSample(_ ref: [UInt8], _ width: Int, _ height: Int, _ dst: inout [UInt8], _ p: Prediction) {
		let (x, y, n, vx, vy, rounding, average) = (p.x, p.y, p.size, p.vx, p.vy, p.rounding, p.average)
		let ix = x + (vx >> 2), iy = y + (vy >> 2), qx = vx & 3, qy = vy & 3
		let m = n + 1
		var window = [Int](repeating: 0, count: m * m)
		for r in 0..<m {
			let row = min(max(iy + r, 0), height - 1) * width
			for c in 0..<m { window[r * m + c] = Int(ref[row + min(max(ix + c, 0), width - 1)]) }
		}
		let taps = [-1, 3, -6, 20, 20, -6, 3, -1]
		func clip(_ v: Int) -> Int { min(max(v, 0), 255) }
		func mirror(_ i: Int) -> Int { i < 0 ? -i - 1 : i > n ? 2 * n + 1 - i : i }
		// Horizontal half samples of every row, vertical half samples of every column.
		var horizontal = [Int](repeating: 0, count: m * n), vertical = [Int](repeating: 0, count: n * m)
		for r in 0..<m {
			for c in 0..<n {
				var s = 0
				for k in 0..<8 { s += taps[k] * window[r * m + mirror(c - 3 + k)] }
				horizontal[r * n + c] = clip((s + 16 - rounding) >> 5)
			}
		}
		for c in 0..<m {
			for r in 0..<n {
				var s = 0
				for k in 0..<8 { s += taps[k] * window[mirror(r - 3 + k) * m + c] }
				vertical[r * m + c] = clip((s + 16 - rounding) >> 5)
			}
		}
		var center = [Int](repeating: 0, count: n * n)
		for c in 0..<n {
			for r in 0..<n {
				var s = 0
				for k in 0..<8 { s += taps[k] * horizontal[mirror(r - 3 + k) * n + c] }
				center[r * n + c] = clip((s + 16 - rounding) >> 5)
			}
		}
		// The grid of whole and half samples: even rows and columns are whole samples.
		func grid(_ gy: Int, _ gx: Int) -> Int {
			let r = gy >> 1, c = gx >> 1
			switch (gy & 1, gx & 1) {
			case (0, 0): return window[r * m + c]
			case (0, 1): return horizontal[r * n + c]
			case (1, 0): return vertical[r * m + c]
			default: return center[r * n + c]
			}
		}
		for r in 0..<n {
			for c in 0..<n {
				let x0 = 2 * c + (qx >> 1), y0 = 2 * r + (qy >> 1)
				var v: Int
				switch (qx & 1, qy & 1) {
				case (0, 0): v = grid(y0, x0)
				case (1, 0): v = (grid(y0, x0) + grid(y0, x0 + 1) + 1 - rounding) >> 1
				case (0, 1): v = (grid(y0, x0) + grid(y0 + 1, x0) + 1 - rounding) >> 1
				default: v = (grid(y0, x0) + grid(y0, x0 + 1) + grid(y0 + 1, x0) + grid(y0 + 1, x0 + 1) + 2 - rounding) >> 2
				}
				let o = (y + r) * width + x + c
				if average { v = (Int(dst[o]) + v + 1) >> 1 }
				dst[o] = UInt8(v)
			}
		}
	}
}
