import Foundation

/// MSB first bit reader over one chunk of an MPEG-4 Part 2 stream; reads past the end give zeros and set `overrun`.
nonisolated struct MPEG4Bits {
	let bytes: [UInt8]
	private(set) var position = 0
	private(set) var overrun = false

	init(_ bytes: [UInt8]) { self.bytes = bytes }

	var bitCount: Int { bytes.count * 8 }
	var remaining: Int { bitCount - position }

	mutating func seek(bit: Int) { position = bit }

	func peek(_ n: Int) -> Int {
		var v = 0
		var p = position
		var left = n
		while left > 0 {
			let index = p >> 3
			let available = 8 - (p & 7)
			let take = min(available, left)
			let byte = index < bytes.count ? Int(bytes[index]) : 0
			v = v << take | (byte >> (available - take)) & ((1 << take) - 1)
			p += take
			left -= take
		}
		return v
	}

	mutating func read(_ n: Int) -> Int {
		let v = peek(n)
		position += n
		if position > bitCount { overrun = true }
		return v
	}

	mutating func skip(_ n: Int) { position += n; if position > bitCount { overrun = true } }
	mutating func flag() -> Bool { read(1) == 1 }

	/// Moves to the next byte boundary.
	mutating func align() { position = (position + 7) & ~7 }
}

/// A variable length code table read from the rows of `MPEG4Tables`: (code, length, payload...) with `stride` values per row.
nonisolated struct MPEG4VLC {
	private var entry: [Int32]
	private var length: [UInt8]
	private let maxLength: Int
	let rows: [Int32]
	let stride: Int

	/// `escape` is an extra code that decodes to -1.
	init(_ rows: [Int32], stride: Int, escape: (code: Int, length: Int)? = nil) {
		self.rows = rows
		self.stride = stride
		var longest = escape?.length ?? 0
		for i in Swift.stride(from: 0, to: rows.count, by: stride) { longest = max(longest, Int(rows[i + 1])) }
		maxLength = longest
		entry = [Int32](repeating: 0, count: 1 << longest)
		length = [UInt8](repeating: 0, count: 1 << longest)
		func add(_ code: Int, _ len: Int, _ value: Int32) {
			let base = code << (longest - len)
			for k in 0..<(1 << (longest - len)) {
				entry[base + k] = value
				length[base + k] = UInt8(len)
			}
		}
		for i in Swift.stride(from: 0, to: rows.count, by: stride) { add(Int(rows[i]), Int(rows[i + 1]), Int32(i / stride + 1)) }
		if let escape { add(escape.code, escape.length, -1) }
	}

	/// The index of the row, -1 for the escape code, nil for no match.
	func read(_ bits: inout MPEG4Bits) -> Int? {
		let window = bits.peek(maxLength)
		let e = entry[window]
		guard e != 0 else { return nil }
		bits.skip(Int(length[window]))
		return e < 0 ? -1 : Int(e) - 1
	}

	func value(_ row: Int, _ column: Int) -> Int { Int(rows[row * stride + column]) }
}
