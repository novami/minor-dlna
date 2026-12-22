import Foundation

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
	func read(_ bits: inout PictureBits) -> Int? {
		let window = bits.peek(maxLength)
		let e = entry[window]
		guard e != 0 else { return nil }
		bits.skip(Int(length[window]))
		return e < 0 ? -1 : Int(e) - 1
	}

	func value(_ row: Int, _ column: Int) -> Int { Int(rows[row * stride + column]) }
}
