import Foundation

/// Packets of an Ogg file with Vorbis or Opus audio.
nonisolated final class OggReader: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private var window: ReadWindow
	private var pos: Int64 = 0
	/// Header packets still to be skipped.
	private var headers: Int
	private var carry: [UInt8] = []
	private var queue = PacketQueue()
	private var lastGranule: Int64 = 0

	init(path: String) throws {
		let src = try ByteSource(path: path)
		window = ReadWindow(src, size: 1 << 18)
		var f = try AudioFiles.probeOgg(src)
		guard let t = f.tracks.first, t.codec == "vorbis" || t.codec == "opus" else { throw ContainerError.unsupported }
		headers = Self.headerCount(t.codec)
		f.tracks[0].timescale = t.codec == "opus" ? 48_000 : t.sampleRate ?? 44_100
		file = f
	}

	private static func headerCount(_ codec: String) -> Int { codec == "vorbis" ? 3 : 2 }

	func next() throws -> Packet? {
		while true {
			if let p = queue.pop() { return p }
			guard try page() else { return nil }
		}
	}

	/// Reads one page; false at the end of the file.
	private func page() throws -> Bool {
		let h = try window.read(pos, 27)
		guard h.count == 27, AudioFiles.sniffOgg(h) else { return false }
		let table = try window.readExactly(pos + 27, Int(h[26])).map(Int.init)
		let body = try window.readExactly(pos + 27 + Int64(table.count), table.reduce(0, +))
		pos += Int64(27 + table.count + body.count)
		if h[5] & 1 == 0 { carry = [] } // the page does not continue a packet
		var fresh: [[UInt8]] = []
		var at = 0
		for size in table {
			carry += body[at..<at + size]
			at += size
			guard size < 255 else { continue }
			if headers > 0 { headers -= 1 } else { fresh.append(carry) }
			carry = []
		}
		guard carry.count <= ByteSource.maxRead else { throw ContainerError.invalid("packet too large") }
		// Times of the packets of a page spread evenly up to its granule position, which is -1 when no packet ends in it.
		let granule = Int64(bitPattern: Array(h[6..<14].reversed()).bigEndian)
		let end = granule >= 0 ? MediaTime.clamp(granule) : lastGranule
		for (i, d) in fresh.enumerated() {
			let t = max(lastGranule + MediaTime.rescale(end - lastGranule, from: Int64(fresh.count), to: Int64(i)), 0)
			queue.append(Packet(track: 0, data: d, pts: t, dts: t, duration: 0, keyframe: true))
		}
		lastGranule = end
		return true
	}

	func seek(to seconds: Double) throws -> Double {
		restart(at: 0)
		lastGranule = 0
		headers = Self.headerCount(file.tracks[0].codec)
		// Past the header packets: the audio starts at this page.
		while headers > 0, try page() {}
		queue.removeAll()
		guard seconds > 0 else { return 0 }
		// Walk the pages until the one that ends after the time and start at the page before it, to warm the decoder up.
		let target = MediaTime.ticks(seconds, Double(file.tracks[0].timescale))
		var previous = pos
		while true {
			let at = pos
			guard try page(), lastGranule < target else { break }
			previous = at
			queue.removeAll()
		}
		restart(at: previous)
		return seconds
	}

	private func restart(at offset: Int64) {
		pos = offset
		carry = []
		queue.removeAll()
	}
}
