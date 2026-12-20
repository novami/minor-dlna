import Foundation

/// Packets of an audio file without a container of streams: MP3, ADTS AAC, FLAC and WAV.
nonisolated final class AudioFileReader: PacketSource, @unchecked Sendable {
	enum Kind { case mp3, adts, flac, wav }

	let file: MediaFile
	private let src: ByteSource
	private let kind: Kind
	private var pos: Int64
	private let start: Int64
	private var end: Int64
	private var index: Int64 = 0
	private var cache: [UInt8] = []
	private var cacheStart: Int64 = 0

	init(path: String, kind: Kind, file: MediaFile) throws {
		src = try ByteSource(path: path)
		self.kind = kind
		var f = file
		let rate = max(f.tracks.first?.sampleRate ?? 44_100, 1)
		f.tracks[0].timescale = rate
		self.file = f
		var first: Int64 = 0
		end = src.size
		switch kind {
		case .mp3, .adts:
			if let tag = try ID3.read(src) { first = Int64(tag.length) }
		case .flac:
			// The frames follow the metadata blocks.
			var p: Int64 = Int64(try ID3.read(src)?.length ?? 0) + 4
			while true {
				let h = try src.read(p, 4)
				guard h.count == 4 else { break }
				p += 4 + Int64(h[1]) << 16 + Int64(h[2]) << 8 + Int64(h[3])
				if h[0] & 0x80 != 0 { break }
			}
			first = p
		case .wav:
			(first, end) = try Self.dataChunk(src)
		}
		start = first
		pos = first
		if kind == .wav { f.tracks[0].codecPrivate = [] }
	}

	private static func dataChunk(_ src: ByteSource) throws -> (Int64, Int64) {
		var p: Int64 = 12
		while p + 8 <= src.size {
			let h = try src.readExactly(p, 8)
			let size = Int64(Array(h[4..<8].reversed()).bigEndian)
			if String(decoding: h[0..<4], as: UTF8.self) == "data" { return (p + 8, min(p + 8 + size, src.size)) }
			p += 8 + size + (size & 1)
		}
		throw ContainerError.invalid("no data chunk")
	}

	private func bytes(_ offset: Int64, _ count: Int) throws -> [UInt8] {
		if offset >= cacheStart, offset + Int64(count) <= cacheStart + Int64(cache.count) {
			let s = Int(offset - cacheStart)
			return Array(cache[s..<s + count])
		}
		cache = try src.read(offset, max(count, 1 << 19))
		cacheStart = offset
		return Array(cache.prefix(count))
	}

	func next() throws -> Packet? {
		let track = file.tracks[0]
		let rate = Int64(track.timescale)
		switch kind {
		case .wav:
			let width = Int64(max((track.channels ?? 1) * bytesPerSample(track.codec), 1))
			let n = min(4096 * width, end - pos) / width * width
			guard n > 0 else { return nil }
			let data = try bytes(pos, Int(n))
			let at = (pos - start) / width
			pos += n
			return Packet(track: 0, data: data, pts: at, dts: at, duration: n / width, keyframe: true)
		case .mp3, .adts:
			while pos + 7 < end {
				let h = try bytes(pos, 7)
				var length = 0, frames: Int64 = 1152
				if kind == .mp3 {
					if h[0] == 0xFF, h[1] & 0xE0 == 0xE0 { length = ElementaryParams.mpegFrameLength(Array(h[0..<4])) }
					frames = h[1] >> 3 & 3 == 3 ? 1152 : 576
					if h[1] >> 1 & 3 == 3 { frames = 384 }
				} else if h[0] == 0xFF, h[1] & 0xF6 == 0xF0 {
					length = Int(h[3] & 3) << 11 | Int(h[4]) << 3 | Int(h[5] >> 5)
					frames = 1024
				}
				guard length > 7, pos + Int64(length) <= end else {
					pos += 1
					continue
				}
				let data = try bytes(pos, length)
				pos += Int64(length)
				// ADTS keeps its headers: the decoder takes raw frames.
				let at = index * frames
				index += 1
				return Packet(track: 0, data: kind == .adts ? Array(data.dropFirst(h[1] & 1 == 0 ? 9 : 7)) : data, pts: at, dts: at, duration: frames, keyframe: true)
			}
			return nil
		case .flac:
			return try nextFlac(rate)
		}
	}

	private func bytesPerSample(_ codec: String) -> Int { codec.contains("16") ? 2 : codec.contains("24") ? 3 : codec.contains("64") ? 8 : codec == "pcm_u8" ? 1 : 4 }

	/// A frame ends where the next valid frame header starts and the checksum of the frame is right.
	private func nextFlac(_ rate: Int64) throws -> Packet? {
		while pos + 16 < end {
			let head = try bytes(pos, 16)
			guard head[0] == 0xFF, head[1] & 0xFE == 0xF8, headerOK(head) else {
				pos += 1
				continue
			}
			var candidate = pos + 16
			while true {
				let limit = min(Int(end - candidate), 1 << 18)
				guard limit > 4 else { break }
				let chunk = try bytes(candidate, limit)
				var found: Int?
				for i in 0..<limit - 3 where chunk[i] == 0xFF && chunk[i + 1] & 0xFE == 0xF8 {
					let h = try bytes(candidate + Int64(i), min(16, Int(end - candidate) - i))
					if h.count >= 6, headerOK(h) {
						let len = Int(candidate + Int64(i) - pos)
						let frame = try bytes(pos, len)
						if FlacEncoder.crc16(frame) == 0 { found = len; break }
					}
				}
				if let len = found {
					let data = try bytes(pos, len)
					pos += Int64(len)
					let blockSize = flacBlockSize(data)
					let at = index
					index += Int64(blockSize)
					return Packet(track: 0, data: data, pts: at, dts: at, duration: Int64(blockSize), keyframe: true)
				}
				candidate += Int64(limit - 3)
				if candidate >= end { break }
			}
			// The last frame runs to the end of the file.
			let data = try bytes(pos, Int(end - pos))
			pos = end
			let blockSize = flacBlockSize(data)
			defer { index += Int64(blockSize) }
			return Packet(track: 0, data: data, pts: index, dts: index, duration: Int64(blockSize), keyframe: true)
		}
		return nil
	}

	private func headerOK(_ h: [UInt8]) -> Bool {
		guard h.count >= 6, h[1] & 0xFE == 0xF8, h[3] >> 1 & 7 != 3, h[2] >> 4 != 0, h[2] & 0xF != 15 else { return false }
		// The checksum of the header sits after the coded number and the optional size fields.
		var n = 4 + Self.numberLength(h[4])
		let sizeCode = h[2] >> 4, rateCode = h[2] & 0xF
		n += sizeCode == 6 ? 1 : sizeCode == 7 ? 2 : 0
		n += rateCode == 12 ? 1 : rateCode == 13 || rateCode == 14 ? 2 : 0
		guard n < h.count else { return false }
		var reg = 0
		for byte in h[0..<n] {
			reg ^= Int(byte)
			for _ in 0..<8 { reg = reg & 0x80 != 0 ? (reg << 1 ^ 0x07) & 0xFF : reg << 1 & 0xFF }
		}
		return reg == Int(h[n])
	}

	/// Bytes of the UTF-8 style number of a frame header, from its first byte.
	private static func numberLength(_ first: UInt8) -> Int {
		first < 0x80 ? 1 : first >= 0xFE ? 7 : first >= 0xFC ? 6 : first >= 0xF8 ? 5 : first >= 0xF0 ? 4 : first >= 0xE0 ? 3 : 2
	}

	private func flacBlockSize(_ f: [UInt8]) -> Int {
		let code = Int(f[2] >> 4)
		switch code {
		case 1: return 192
		case 2...5: return 576 << (code - 2)
		case 6: return Int(f[4 + Self.numberLength(f[4])]) + 1
		case 7: return Int(f[4 + Self.numberLength(f[4])]) << 8 + Int(f[5 + Self.numberLength(f[4])]) + 1
		default: return 256 << (code - 8)
		}
	}

	func seek(to seconds: Double) throws -> Double {
		index = 0
		pos = start
		guard seconds > 0 else { return 0 }
		let total = file.durationMs.map { Double($0) / 1000 } ?? 0
		let rate = Double(file.tracks[0].timescale)
		switch kind {
		case .wav:
			let width = Int64(max((file.tracks[0].channels ?? 1) * bytesPerSample(file.tracks[0].codec), 1))
			pos = start + Int64(seconds * rate) * width
			index = Int64(seconds * rate)
		default:
			guard total > 0 else { return 0 }
			pos = start + Int64(Double(end - start) * min(seconds / total, 1))
			index = Int64(seconds * rate)
		}
		return seconds
	}
}
