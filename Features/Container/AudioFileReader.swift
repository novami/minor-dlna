import Foundation

/// Packets of an audio file without a container of streams: MP3, ADTS AAC, FLAC and WAV.
nonisolated final class AudioFileReader: PacketSource, @unchecked Sendable {
	enum Kind { case mp3, adts, flac, wav }

	let file: MediaFile
	private let kind: Kind
	private var pos: Int64
	private let start: Int64
	private var end: Int64
	/// Time of the next frame in samples.
	private var position: Int64 = 0
	private var window: ReadWindow

	init(path: String, kind: Kind, file: MediaFile) throws {
		let src = try ByteSource(path: path)
		window = ReadWindow(src, size: 1 << 19)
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

	func next() throws -> Packet? {
		switch kind {
		case .wav:
			let n = min(4096 * width, end - pos) / width * width
			guard n > 0 else { return nil }
			let data = try window.read(pos, Int(n))
			let at = (pos - start) / width
			pos += n
			return Packet(track: 0, data: data, pts: at, dts: at, duration: n / width, keyframe: true)
		case .mp3, .adts:
			while pos + 7 < end {
				let h = try window.readExactly(pos, 7)
				var length = 0, skipped = 0, samples: Int64 = 1024
				if kind == .mp3 {
					if let f = MPEGAudioHeader(h, at: 0) { (length, samples) = (f.length, Int64(f.samples)) }
				} else if let f = ADTSHeader(h, at: 0) {
					// The decoder takes raw frames.
					(length, skipped) = (f.length, f.headerLength)
				}
				guard length > max(skipped, 7), pos + Int64(length) <= end else {
					pos += 1
					continue
				}
				let data = try window.readExactly(pos, length)
				pos += Int64(length)
				defer { position += samples }
				return Packet(track: 0, data: skipped > 0 ? Array(data.dropFirst(skipped)) : data, pts: position, dts: position, duration: samples, keyframe: true)
			}
			return nil
		case .flac:
			return try nextFlac()
		}
	}

	/// Bytes of one sample of all channels in a WAV file.
	private var width: Int64 { Int64((file.tracks[0].channels ?? 1) * PCMDecoder.bytesPerSample(file.tracks[0].codec)) }

	/// A frame ends where the next valid frame header starts and the checksum of the frame is right.
	private func nextFlac() throws -> Packet? {
		while pos + 16 < end {
			let head = try window.readExactly(pos, 16)
			guard head[0] == 0xFF, head[1] & 0xFE == 0xF8, headerOK(head) else {
				pos += 1
				continue
			}
			var candidate = pos + 16
			while true {
				let limit = min(Int(end - candidate), 1 << 18)
				guard limit > 4 else { break }
				let chunk = try window.readExactly(candidate, limit)
				for i in 0..<limit - 3 where chunk[i] == 0xFF && chunk[i + 1] & 0xFE == 0xF8 {
					let h = try window.read(candidate + Int64(i), min(16, Int(end - candidate) - i))
					guard h.count >= 6, headerOK(h) else { continue }
					let frame = try window.readExactly(pos, Int(candidate + Int64(i) - pos))
					if FlacEncoder.crc16(frame) == 0 { return flacPacket(frame) }
				}
				candidate += Int64(limit - 3)
				if candidate - pos > Self.maxFlacFrame { break }
			}
			// The last frame runs to the end of the file; without an end near the header was a false one.
			if end - pos <= Self.maxFlacFrame { return flacPacket(try window.readExactly(pos, Int(end - pos))) }
			pos += 1
		}
		return nil
	}

	/// 65535 samples of 8 channels with 32 bits, and some.
	private static let maxFlacFrame: Int64 = 3 << 20

	private func flacPacket(_ frame: [UInt8]) -> Packet {
		pos += Int64(frame.count)
		let samples = Int64(flacBlockSize(frame))
		defer { position += samples }
		return Packet(track: 0, data: frame, pts: position, dts: position, duration: samples, keyframe: true)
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
		position = 0
		pos = start
		guard seconds > 0 else { return 0 }
		let total = file.durationMs.map { Double($0) / 1000 } ?? 0
		let rate = Double(file.tracks[0].timescale)
		switch kind {
		case .wav:
			pos = start + min(MediaTime.ticks(seconds, rate), (end - start) / width) * width
		default:
			guard total > 0 else { return 0 }
			pos = start + Int64(Double(end - start) * min(seconds / total, 1))
			position = MediaTime.ticks(seconds, rate)
		}
		return seconds
	}
}
