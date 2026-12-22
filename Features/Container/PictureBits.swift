import Foundation

/// MSB first bit reader over one data unit of the app's own video decoders; reads past the end give zeros and set `overrun`.
nonisolated struct PictureBits {
	private let bytes: [UInt8]
	private(set) var position = 0
	private(set) var overrun = false

	init(_ bytes: [UInt8]) { self.bytes = bytes }

	private var bitCount: Int { bytes.count * 8 }
	var remaining: Int { bitCount - position }

	mutating func seek(bit: Int) { position = bit }

	/// Up to 32 bits without advancing.
	func peek(_ n: Int) -> Int {
		if n == 0 { return 0 }
		let index = position >> 3
		var window: UInt64 = 0
		for i in 0..<5 { window = window << 8 | UInt64(index + i < bytes.count ? bytes[index + i] : 0) }
		return Int((window >> UInt64(40 - (position & 7) - n)) & ((1 << UInt64(n)) - 1))
	}

	mutating func read(_ n: Int) -> Int {
		let v = peek(n)
		skip(n)
		return v
	}

	mutating func skip(_ n: Int) { position += n; if position > bitCount { overrun = true } }
	mutating func flag() -> Bool { read(1) == 1 }

	/// The code of VC-1 with 0 as 0, 10 as 1 and 11 as 2.
	mutating func code012() -> Int { flag() ? 1 + read(1) : 0 }
}
