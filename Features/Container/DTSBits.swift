import Foundation

/// MSB first bit reader over a DTS frame; reads past the end give zeros and set `overrun`.
nonisolated struct DTSBits {
	private let bytes: [UInt8]
	private(set) var position = 0
	private(set) var overrun = false

	init(_ bytes: [UInt8]) { self.bytes = bytes }

	mutating func read(_ n: Int) -> Int {
		var v = 0
		var left = n
		while left > 0 {
			let index = position >> 3
			guard index < bytes.count else {
				overrun = true
				v <<= left
				position += left
				break
			}
			let available = 8 - (position & 7)
			let take = min(available, left)
			v = v << take | Int(bytes[index] >> UInt8(available - take)) & ((1 << take) - 1)
			position += take
			left -= take
		}
		return v
	}

	mutating func signed(_ n: Int) -> Int {
		let v = read(n)
		return n > 0 && v >> (n - 1) & 1 == 1 ? v - (1 << n) : v
	}
}

/// A Huffman code book as a binary tree; the leaves hold the decoded values.
nonisolated struct DTSHuffman {
	private var children: [Int32] = [0, 0]
	private var values: [Int32] = []

	/// `table` lists (value, length, code) triples.
	init(_ table: [Int32]) {
		for i in stride(from: 0, to: table.count, by: 3) {
			let (value, length, code) = (table[i], Int(table[i + 1]), Int(table[i + 2]))
			var node = 0
			for b in stride(from: length - 1, through: 0, by: -1) {
				let bit = code >> b & 1
				if b == 0 {
					values.append(value)
					children[node * 2 + bit] = Int32(-values.count)
				} else {
					if children[node * 2 + bit] == 0 {
						children += [0, 0]
						children[node * 2 + bit] = Int32(children.count / 2 - 1)
					}
					node = Int(children[node * 2 + bit])
				}
			}
		}
	}

	func read(_ bits: inout DTSBits) throws -> Int {
		var node = 0
		while true {
			let next = children[node * 2 + bits.read(1)]
			if next < 0 { return Int(values[Int(-next) - 1]) }
			guard next > 0, !bits.overrun else { throw DTSDecoder.Failure.invalid }
			node = Int(next)
		}
	}
}
