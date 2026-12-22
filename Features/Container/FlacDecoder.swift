import Foundation

/// Decodes FLAC frames: constant, verbatim, fixed and LPC subframes with Rice coded residuals.
nonisolated final class FlacDecoder: AudioDecoder {
	enum Failure: Error { case invalid(String) }

	let channels: Int
	let sampleRate: Double
	let bitsPerSample: Int

	/// `info` is the 34 bytes of the STREAMINFO block.
	init(streamInfo info: [UInt8]) throws {
		guard info.count >= 34 else { throw Failure.invalid("stream info") }
		var r = FlacBits(Array(info[10..<18]))
		sampleRate = Double(r.read(20))
		channels = r.read(3) + 1
		bitsPerSample = r.read(5) + 1
		guard sampleRate > 0, bitsPerSample >= 4 else { throw Failure.invalid("stream info values") }
	}

	/// From the codec data of Matroska or MP4: "fLaC" and the blocks, or the STREAMINFO alone.
	convenience init(codecPrivate p: [UInt8]) throws {
		if p.starts(with: Array("fLaC".utf8)), p.count >= 4 + 4 + 34 {
			try self.init(streamInfo: Array(p[8..<42]))
		} else if p.count >= 38, p[0] & 0x7F == 0 {
			try self.init(streamInfo: Array(p[4..<38]))
		} else {
			try self.init(streamInfo: p)
		}
	}

	/// Interleaved Float32 samples of one frame, in the channel order of the system codecs.
	func decode(_ packet: [UInt8]) throws -> [Float] {
		var r = FlacBits(packet)
		guard r.read(14) == 0x3FFE else { throw Failure.invalid("sync") }
		_ = r.read(2) // reserved, blocking strategy
		let sizeCode = r.read(4), rateCode = r.read(4), assignment = r.read(4), depthCode = r.read(3)
		_ = r.read(1)
		_ = try r.utf8Number()
		var blockSize = 0
		switch sizeCode {
		case 1: blockSize = 192
		case 2...5: blockSize = 576 << (sizeCode - 2)
		case 6: blockSize = r.read(8) + 1
		case 7: blockSize = r.read(16) + 1
		case 8...15: blockSize = 256 << (sizeCode - 8)
		default: throw Failure.invalid("block size")
		}
		if rateCode == 12 { _ = r.read(8) } else if rateCode == 13 || rateCode == 14 { _ = r.read(16) }
		_ = r.read(8) // crc-8
		let depth = [bitsPerSample, 8, 12, 0, 16, 20, 24, 32][depthCode]
		guard depth > 0, blockSize > 0 else { throw Failure.invalid("frame header") }
		let count = assignment < 8 ? assignment + 1 : 2
		guard count == channels else { throw Failure.invalid("channel count") }
		var data = [[Int]](repeating: [], count: count)
		for c in 0..<count {
			// The side channel has one bit more.
			let extra = (assignment == 8 && c == 1) || (assignment == 9 && c == 0) || (assignment == 10 && c == 1) ? 1 : 0
			data[c] = try subframe(&r, blockSize: blockSize, depth: depth + extra)
		}
		switch assignment {
		// Wrapping operators here and in the predictors: a damaged frame can give numbers of any size.
		case 8: for i in 0..<blockSize { data[1][i] = data[0][i] &- data[1][i] }
		case 9: for i in 0..<blockSize { data[0][i] &+= data[1][i] }
		case 10:
			for i in 0..<blockSize {
				let side = data[1][i]
				let mid = data[0][i] << 1 | (side & 1)
				data[0][i] = (mid &+ side) >> 1
				data[1][i] = (mid &- side) >> 1
			}
		default: break
		}
		let scale = Float(1) / Float(1 << (depth - 1))
		var out = [Float](repeating: 0, count: blockSize * count)
		let order = Self.order(count)
		for (o, c) in order.enumerated() { for i in 0..<blockSize { out[i * count + o] = Float(data[c][i]) * scale } }
		return out
	}

	/// For each output channel the channel of the FLAC order it comes from.
	private static func order(_ n: Int) -> [Int] {
		switch n {
		case 7: return [0, 1, 2, 3, 5, 6, 4]
		case 8: return [0, 1, 2, 3, 6, 7, 4, 5]
		default: return Array(0..<n)
		}
	}

	private func subframe(_ r: inout FlacBits, blockSize: Int, depth: Int) throws -> [Int] {
		guard r.read(1) == 0 else { throw Failure.invalid("subframe") }
		let type = r.read(6)
		var wasted = 0
		if r.read(1) == 1 {
			wasted = 1
			while r.read(1) == 0, !r.ended { wasted += 1 }
		}
		let bits = depth - wasted
		var out = [Int](repeating: 0, count: blockSize)
		switch type {
		case 0:
			let v = r.signed(bits)
			for i in 0..<blockSize { out[i] = v }
		case 1:
			for i in 0..<blockSize { out[i] = r.signed(bits) }
		case 8...12:
			let order = type - 8
			for i in 0..<min(order, blockSize) { out[i] = r.signed(bits) }
			try residual(&r, &out, order: order, blockSize: blockSize)
			for i in order..<blockSize {
				let a = out[i - 1], b = order > 1 ? out[i - 2] : 0, c = order > 2 ? out[i - 3] : 0, d = order > 3 ? out[i - 4] : 0
				switch order {
				case 1: out[i] &+= a
				case 2: out[i] &+= 2 &* a &- b
				case 3: out[i] &+= 3 &* a &- 3 &* b &+ c
				case 4: out[i] &+= 4 &* a &- 6 &* b &+ 4 &* c &- d
				default: break
				}
			}
		case 32...63:
			let order = type - 31
			guard order < blockSize else { throw Failure.invalid("lpc order") }
			for i in 0..<order { out[i] = r.signed(bits) }
			let precision = r.read(4) + 1
			var shift = r.read(5)
			if shift >= 16 { shift -= 32 }
			var coefficients: [Int] = []
			for _ in 0..<order { coefficients.append(r.signed(precision)) }
			try residual(&r, &out, order: order, blockSize: blockSize)
			for i in order..<blockSize {
				var sum = 0
				for j in 0..<order { sum &+= coefficients[j] &* out[i - 1 - j] }
				out[i] &+= shift >= 0 ? sum >> shift : sum << -shift
			}
		default:
			throw Failure.invalid("subframe type")
		}
		if wasted > 0 { for i in 0..<blockSize { out[i] <<= wasted } }
		guard !r.ended else { throw Failure.invalid("frame ends early") }
		return out
	}

	private func residual(_ r: inout FlacBits, _ out: inout [Int], order: Int, blockSize: Int) throws {
		let method = r.read(2)
		guard method < 2 else { throw Failure.invalid("residual method") }
		let partitionOrder = r.read(4)
		let partitions = 1 << partitionOrder
		guard blockSize >> partitionOrder >= order, blockSize % partitions == 0 else { throw Failure.invalid("partitions") }
		var i = order
		for p in 0..<partitions {
			let n = (blockSize >> partitionOrder) - (p == 0 ? order : 0)
			let param = r.read(method == 0 ? 4 : 5)
			if param == (method == 0 ? 15 : 31) {
				let bits = r.read(5)
				for _ in 0..<n {
					out[i] = r.signed(bits)
					i += 1
				}
			} else {
				for _ in 0..<n {
					var q = 0
					while r.read(1) == 0 {
						q += 1
						if r.ended { throw Failure.invalid("rice code") }
					}
					let v = q << param | r.read(param)
					out[i] = v & 1 == 1 ? -(v >> 1) - 1 : v >> 1
					i += 1
				}
			}
		}
	}
}

/// Reads bits most significant first.
nonisolated struct FlacBits {
	let bytes: [UInt8]
	var position = 0
	var ended: Bool { position > bytes.count * 8 }

	init(_ bytes: [UInt8]) { self.bytes = bytes }

	mutating func read(_ n: Int) -> Int {
		var v = 0
		for _ in 0..<n {
			let byte = position >> 3
			let bit = byte < bytes.count ? Int(bytes[byte] >> UInt8(7 - position & 7)) & 1 : 0
			v = v << 1 | bit
			position += 1
		}
		return v
	}

	/// Two's complement number of the given width.
	mutating func signed(_ n: Int) -> Int {
		guard n > 0 else { return 0 }
		let v = read(n)
		return v >> (n - 1) & 1 == 1 ? v - (1 << n) : v
	}

	/// The UTF-8 style number of a frame header, up to 36 bits.
	mutating func utf8Number() throws -> Int {
		let first = read(8)
		var extra = 0
		if first & 0x80 == 0 { return first }
		while first & (0x80 >> (extra + 1)) != 0, extra < 7 { extra += 1 }
		guard extra >= 1 else { throw FlacDecoder.Failure.invalid("number") }
		var v = first & (0x3F >> extra)
		for _ in 0..<extra { v = v << 6 | read(8) & 0x3F }
		return v
	}
}
