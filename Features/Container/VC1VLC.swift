import Foundation

/// A prefix code table: decodes to the index of the code in the table it was built from, or to a given symbol.
nonisolated struct VC1VLC {
	private static let fastBits = 9
	private var fastSymbol: [Int32]
	private var fastLength: [UInt8]
	private var fastNode: [Int32]
	/// Trie children, `[2 * node]` for bit 0 and `[2 * node + 1]` for bit 1. Positive values are nodes, leaves are `-(symbol + 1)`.
	private var children: [Int32] = [0, 0]

	init(_ code: VC1Tables.Code, symbols: [Int]? = nil) {
		var trie: [Int32] = [0, 0]
		for i in 0..<code.codes.count {
			let symbol = Int32(symbols?[i] ?? i)
			let length = Int(code.sizes[i])
			var node = 0
			for b in stride(from: length - 1, through: 0, by: -1) {
				let bit = Int(code.codes[i] >> UInt32(b)) & 1
				let slot = node * 2 + bit
				if b == 0 {
					trie[slot] = -(symbol + 1)
				} else {
					if trie[slot] <= 0 {
						trie.append(0)
						trie.append(0)
						trie[slot] = Int32(trie.count / 2 - 1)
					}
					node = Int(trie[slot])
				}
			}
		}
		children = trie
		let size = 1 << Self.fastBits
		fastSymbol = [Int32](repeating: -2, count: size)
		fastLength = [UInt8](repeating: 0, count: size)
		fastNode = [Int32](repeating: 0, count: size)
		for prefix in 0..<size {
			var node = 0
			var depth = 0
			var done = false
			while depth < Self.fastBits && !done {
				let bit = (prefix >> (Self.fastBits - 1 - depth)) & 1
				let next = trie[node * 2 + bit]
				depth += 1
				if next < 0 {
					fastSymbol[prefix] = -(next + 1)
					fastLength[prefix] = UInt8(depth)
					done = true
				} else if next == 0 {
					done = true
				} else {
					node = Int(next)
				}
			}
			if !done {
				fastSymbol[prefix] = -1
				fastNode[prefix] = Int32(node)
			}
		}
	}

	/// The decoded symbol, nil when the bits match no code.
	func read(_ bits: inout PictureBits) -> Int? {
		let window = bits.peek(Self.fastBits)
		let symbol = fastSymbol[window]
		if symbol >= 0 {
			bits.skip(Int(fastLength[window]))
			return Int(symbol)
		}
		if symbol == -2 { return nil }
		bits.skip(Self.fastBits)
		var node = Int(fastNode[window])
		while true {
			let next = children[node * 2 + bits.read(1)]
			if next < 0 { return Int(-(next + 1)) }
			if next == 0 { return nil }
			node = Int(next)
		}
	}
}

/// Removes the emulation prevention bytes (00 00 03 -> 00 00) of an advanced profile data unit.
nonisolated func vc1Unescape(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
	var out = [UInt8]()
	out.reserveCapacity(bytes.count)
	var zeros = 0
	for b in bytes {
		if zeros >= 2 && b == 3 {
			zeros = 0
			continue
		}
		zeros = b == 0 ? zeros + 1 : 0
		out.append(b)
	}
	return out
}
