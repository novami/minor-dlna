import Foundation

/// Reads bits least significant first, as Vorbis packs them.

nonisolated struct VorbisBits {
	let bytes: [UInt8]
	var position = 0
	var ended = false

	init(_ bytes: [UInt8]) { self.bytes = bytes }

	/// Up to 32 bits, least significant first; reading past the end gives zeros and sets `ended`.
	mutating func read(_ n: Int) -> Int {
		var v = 0
		var got = 0
		while got < n {
			let byte = position >> 3
			guard byte < bytes.count else {
				ended = true
				return v
			}
			let offset = position & 7
			let take = min(8 - offset, n - got)
			v |= (Int(bytes[byte]) >> offset & ((1 << take) - 1)) << got
			got += take
			position += take
		}
		return v
	}

	mutating func flag() -> Bool { read(1) == 1 }

	/// Position of the highest set bit; zero for values that are not positive.
	static func ilog(_ x: Int) -> Int { x <= 0 ? 0 : Int.bitWidth - x.leadingZeroBitCount }
}

nonisolated final class VorbisCodebook {
	let dimensions: Int
	let entries: Int
	/// Decision tree: for each node its two children, -1 for none; leaves carry an entry number.
	var left: [Int32] = [-1], right: [Int32] = [-1], leaf: [Int32] = [-1]
	var full: [Bool] = [false]
	var parent: [Int32] = [-1]
	/// Entries times dimensions values, empty without a value mapping.
	var vectors: [Float] = []
	var used = 0
	var onlyEntry = -1

	init(_ b: inout VorbisBits) throws {
		guard b.read(24) == 0x564342 else { throw VorbisDecoder.Failure.invalid("codebook sync") }
		dimensions = b.read(16)
		entries = b.read(24)
		guard dimensions > 0, entries > 0, entries <= 1 << 22 else { throw VorbisDecoder.Failure.invalid("codebook size") }
		var lengths = [Int](repeating: 0, count: entries)
		if !b.flag() { // not ordered
			let sparse = b.flag()
			for i in 0..<entries {
				if sparse, !b.flag() { continue }
				lengths[i] = b.read(5) + 1
			}
		} else {
			var current = 0
			var length = b.read(5) + 1
			while current < entries {
				let n = b.read(VorbisBits.ilog(entries - current))
				guard current + n <= entries, length <= 32 else { throw VorbisDecoder.Failure.invalid("ordered lengths") }
				for i in current..<current + n { lengths[i] = length }
				current += n
				length += 1
				if b.ended { throw VorbisDecoder.Failure.invalid("codebook ends") }
			}
		}
		for (i, l) in lengths.enumerated() where l > 0 {
			used += 1
			onlyEntry = i
		}
		if used > 1 { for (i, l) in lengths.enumerated() where l > 0 { try insert(entry: i, length: l) } }
		let type = b.read(4)
		guard type <= 2 else { throw VorbisDecoder.Failure.invalid("lookup type") }
		if type > 0 {
			let minimum = Self.float32(b.read(32)), delta = Self.float32(b.read(32))
			let bits = b.read(4) + 1
			let sequence = b.flag()
			let count = type == 1 ? Self.lookup1Values(entries, dimensions) : entries * dimensions
			var multiplicands = [Int](repeating: 0, count: count)
			for i in 0..<count { multiplicands[i] = b.read(bits) }
			vectors = [Float](repeating: 0, count: entries * dimensions)
			for entry in 0..<entries {
				var last: Float = 0
				var divisor = 1
				for d in 0..<dimensions {
					let m = type == 1 ? multiplicands[entry / divisor % count] : multiplicands[entry * dimensions + d]
					let v = Float(m) * delta + minimum + last
					vectors[entry * dimensions + d] = v
					if sequence { last = v }
					if type == 1 { divisor *= count }
				}
			}
		}
		if b.ended { throw VorbisDecoder.Failure.invalid("codebook ends") }
	}

	static func float32(_ x: Int) -> Float {
		let mantissa = Float(x & 0x1F_FFFF), exponent = Int(x >> 21 & 0x3FF)
		return (x & 0x8000_0000 != 0 ? -mantissa : mantissa) * Float(sign: .plus, exponent: exponent - 788, significand: 1)
	}

	static func lookup1Values(_ entries: Int, _ dimensions: Int) -> Int {
		var r = Int(pow(Double(entries), 1 / Double(dimensions)))
		while pow(Double(r + 1), Double(dimensions)) <= Double(entries) { r += 1 }
		while r > 1, pow(Double(r), Double(dimensions)) > Double(entries) { r -= 1 }
		return r
	}

	/// The leftmost free codeword of the length, as the specification assigns them.
	private func insert(entry: Int, length: Int) throws {
		func free(_ node: Int, _ depth: Int) -> Int? {
			if full[node] { return nil }
			if depth == length {
				guard leaf[node] < 0, left[node] < 0, right[node] < 0 else { return nil }
				return node
			}
			if leaf[node] >= 0 { return nil }
			for side in 0..<2 {
				var child = Int(side == 0 ? left[node] : right[node])
				if child < 0 {
					child = left.count
					left.append(-1)
					right.append(-1)
					leaf.append(-1)
					full.append(false)
					parent.append(Int32(node))
					if side == 0 { left[node] = Int32(child) } else { right[node] = Int32(child) }
				}
				if let found = free(child, depth + 1) { return found }
			}
			return nil
		}
		guard let node = free(0, 0) else { throw VorbisDecoder.Failure.invalid("overspecified codebook") }
		leaf[node] = Int32(entry)
		full[node] = true
		// A node whose children are both full is full too.
		var n = node
		while parent[n] >= 0 {
			let p = Int(parent[n])
			guard left[p] >= 0, right[p] >= 0, full[Int(left[p])], full[Int(right[p])] else { break }
			full[p] = true
			n = p
		}
	}

	func scalar(_ b: inout VorbisBits) -> Int {
		if used == 1 {
			_ = b.read(1)
			return onlyEntry
		}
		var node = 0
		while true {
			let next = b.read(1) == 0 ? left[node] : right[node]
			guard next >= 0, !b.ended else { return -1 }
			node = Int(next)
			if leaf[node] >= 0 { return Int(leaf[node]) }
		}
	}
}
