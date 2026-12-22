import Foundation

nonisolated enum ContainerError: Error, Equatable {
	case truncated
	case invalid(String)
	case unsupported
}

/// Random-access reads of a file. Every container parser goes through it, so a damaged file can only fail, never overrun.
nonisolated final class ByteSource: @unchecked Sendable {
	static let maxRead = 64 << 20

	let size: Int64
	private let fd: Int32

	init(path: String) throws {
		fd = open(path, O_RDONLY | O_CLOEXEC)
		guard fd >= 0 else { throw ContainerError.invalid("cannot open the file") }
		var st = stat()
		guard fstat(fd, &st) == 0, st.st_size >= 0 else {
			close(fd)
			throw ContainerError.invalid("cannot stat the file")
		}
		size = Int64(st.st_size)
		_ = fcntl(fd, F_RDAHEAD, 1) // the readers mostly go forward through the file
	}

	deinit { close(fd) }

	/// Up to count bytes from offset; shorter at the end of the file, empty past it.
	func read(_ offset: Int64, _ count: Int) throws -> [UInt8] {
		guard offset >= 0, count >= 0, count <= Self.maxRead else { throw ContainerError.invalid("read out of range") }
		let n = Int(min(Int64(count), max(size - offset, 0)))
		if n == 0 { return [] }
		var buf = [UInt8](repeating: 0, count: n)
		var done = 0
		while done < n {
			let r = buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress.map { $0 + done }, n - done, off_t(offset) + off_t(done)) }
			if r < 0 {
				if errno == EINTR { continue }
				throw ContainerError.invalid("read failed")
			}
			if r == 0 { return Array(buf[0..<done]) }
			done += r
		}
		return buf
	}

	/// Exactly count bytes or an error.
	func readExactly(_ offset: Int64, _ count: Int) throws -> [UInt8] {
		let b = try read(offset, count)
		guard b.count == count else { throw ContainerError.truncated }
		return b
	}
}

/// Small reads that mostly go forward, served from a larger piece of the file kept in memory.
nonisolated struct ReadWindow {
	private let src: ByteSource
	private let size: Int
	private var bytes: [UInt8] = []
	private var start: Int64 = 0

	init(_ src: ByteSource, size: Int) {
		self.src = src
		self.size = size
	}

	/// Up to count bytes from offset; shorter at the end of the file.
	mutating func read(_ offset: Int64, _ count: Int) throws -> [UInt8] {
		if offset < start || offset - start > Int64(bytes.count - count) {
			bytes = try src.read(offset, max(count, size))
			start = offset
		}
		let from = Int(offset - start)
		return Array(bytes[from..<min(from + count, bytes.count)])
	}

	/// Exactly count bytes or an error.
	mutating func readExactly(_ offset: Int64, _ count: Int) throws -> [UInt8] {
		let b = try read(offset, count)
		guard b.count == count else { throw ContainerError.truncated }
		return b
	}
}

/// Packets made ahead of the call that asks for them, handed out in order.
nonisolated struct PacketQueue {
	private var packets: [Packet] = []
	private var head = 0

	mutating func pop() -> Packet? {
		guard head < packets.count else {
			removeAll()
			return nil
		}
		defer { head += 1 }
		return packets[head]
	}

	mutating func append(_ p: Packet) { packets.append(p) }
	mutating func append(contentsOf p: [Packet]) { packets += p }

	mutating func removeAll() {
		packets.removeAll(keepingCapacity: true)
		head = 0
	}
}

/// Reads numbers and strings from a byte array; reading past the end throws instead of trapping.
nonisolated struct Cursor {
	let bytes: [UInt8]
	var pos: Int
	let end: Int

	init(_ bytes: [UInt8], from: Int = 0, to: Int? = nil) {
		self.bytes = bytes
		pos = from
		end = min(to ?? bytes.count, bytes.count)
	}

	var remaining: Int { max(end - pos, 0) }
	var atEnd: Bool { pos >= end }

	mutating func skip(_ n: Int) throws {
		guard n >= 0, n <= remaining else { throw ContainerError.truncated }
		pos += n
	}

	mutating func take(_ n: Int) throws -> [UInt8] {
		guard n >= 0, n <= remaining else { throw ContainerError.truncated }
		defer { pos += n }
		return Array(bytes[pos..<pos + n])
	}

	mutating func u8() throws -> Int {
		guard pos < end else { throw ContainerError.truncated }
		defer { pos += 1 }
		return Int(bytes[pos])
	}

	mutating func be(_ n: Int) throws -> UInt64 {
		guard n >= 0, n <= 8, n <= remaining else { throw ContainerError.truncated }
		var v: UInt64 = 0
		for i in 0..<n { v = v << 8 | UInt64(bytes[pos + i]) }
		pos += n
		return v
	}

	mutating func le(_ n: Int) throws -> UInt64 {
		guard n >= 0, n <= 8, n <= remaining else { throw ContainerError.truncated }
		var v: UInt64 = 0
		for i in 0..<n { v |= UInt64(bytes[pos + i]) << UInt64(8 * i) }
		pos += n
		return v
	}

	mutating func u16() throws -> Int { Int(try be(2)) }
	mutating func u32() throws -> Int { Int(try be(4)) }
	mutating func u16le() throws -> Int { Int(try le(2)) }
	mutating func u32le() throws -> Int { Int(try le(4)) }
}

nonisolated extension Array where Element == UInt8 {
	/// Big-endian unsigned number of 1 to 8 bytes, 0 for anything else.
	var bigEndian: UInt64 {
		count <= 8 ? reduce(0) { $0 << 8 | UInt64($1) } : 0
	}

	/// Lenient UTF-8, stops at the first NUL like C strings in container headers.
	var cString: String {
		String(decoding: prefix { $0 != 0 }, as: UTF8.self)
	}
}
