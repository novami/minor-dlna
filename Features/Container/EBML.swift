import Foundation

/// The binary element format of Matroska and WebM.
nonisolated enum EBML {
	struct Header {
		let id: UInt32
		/// nil when the size is unknown (live streams).
		let size: Int64?
		let length: Int
	}

	/// Element header at the start of bytes, nil when it does not fit.
	static func header(_ b: [UInt8], at p: Int = 0) -> Header? {
		guard p < b.count else { return nil }
		let idLen = b[p].leadingZeroBitCount + 1
		guard idLen <= 4, p + idLen < b.count else { return nil }
		var id: UInt32 = 0
		for i in 0..<idLen { id = id << 8 | UInt32(b[p + i]) }
		let q = p + idLen
		let sizeLen = b[q].leadingZeroBitCount + 1
		guard sizeLen <= 8, q + sizeLen <= b.count else { return nil }
		var v = UInt64(b[q]) & (0xFF >> UInt64(sizeLen))
		var allOnes = v == 0xFF >> UInt64(sizeLen)
		for i in 1..<sizeLen {
			v = v << 8 | UInt64(b[q + i])
			if b[q + i] != 0xFF { allOnes = false }
		}
		return Header(id: id, size: allOnes ? nil : Int64(clamping: v), length: idLen + sizeLen)
	}

	/// Element header at an offset of the file.
	static func header(_ src: ByteSource, at offset: Int64) throws -> Header? {
		header(try src.read(offset, 12))
	}

	/// Children of a master element held in memory. Stops at a damaged element.
	static func children(_ b: [UInt8]) -> [(id: UInt32, data: Range<Int>)] {
		var out: [(UInt32, Range<Int>)] = []
		var p = 0
		while let h = header(b, at: p) {
			let start = p + h.length
			let size = h.size ?? Int64(b.count - start)
			guard size >= 0, size <= Int64(b.count - start) else { break }
			out.append((h.id, start..<start + Int(size)))
			p = start + Int(size)
		}
		return out
	}

	/// A variable-length number as used for track numbers in blocks, marker bit removed.
	static func uintBytes(_ b: [UInt8]) throws -> UInt64 {
		guard let first = b.first, first != 0 else { throw ContainerError.invalid("bad number") }
		var v = UInt64(first) & (0xFF >> UInt64(first.leadingZeroBitCount + 1))
		for x in b.dropFirst() { v = v << 8 | UInt64(x) }
		return v
	}

	static func uint(_ b: ArraySlice<UInt8>) -> UInt64 { Array(b).bigEndian }

	static func float(_ b: ArraySlice<UInt8>) -> Double? {
		switch b.count {
		case 4: return Double(Float(bitPattern: UInt32(truncatingIfNeeded: uint(b))))
		case 8: return Double(bitPattern: uint(b))
		default: return nil
		}
	}

	static func string(_ b: ArraySlice<UInt8>) -> String { Array(b).cString }
}
