import Foundation

/// Packets of an Ogg file with Vorbis or Opus audio.
nonisolated final class OggReader: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let src: ByteSource
	private var pos: Int64 = 0
	private var headers: Int
	private var carry: [UInt8] = []
	private var queue: [Packet] = []
	private var queueHead = 0
	private var lastGranule: Int64 = 0
	private var packets = 0
	private let rate: Int64

	init(path: String) throws {
		src = try ByteSource(path: path)
		var f = try AudioFiles.probeOgg(src)
		guard let t = f.tracks.first, t.codec == "vorbis" || t.codec == "opus" else { throw ContainerError.unsupported }
		headers = t.codec == "vorbis" ? 3 : 2
		rate = Int64(t.codec == "opus" ? 48_000 : t.sampleRate ?? 44_100)
		f.tracks[0].timescale = Int(rate)
		file = f
	}

	func next() throws -> Packet? {
		while true {
			if queueHead < queue.count {
				defer { queueHead += 1 }
				return queue[queueHead]
			}
			queue.removeAll(keepingCapacity: true)
			queueHead = 0
			guard try page() else { return nil }
		}
	}

	/// Reads one page; false at the end of the file.
	private func page() throws -> Bool {
		let h = try src.read(pos, 27)
		guard h.count == 27, h[0] == 0x4F, h[1] == 0x67, h[2] == 0x67, h[3] == 0x53 else { return false }
		let count = Int(h[26])
		let table = try src.readExactly(pos + 27, count)
		var at = pos + 27 + Int64(count)
		let granule = Int64(bitPattern: Array(h[6..<14].reversed()).bigEndian)
		let continued = h[5] & 1 != 0
		if !continued { carry = [] }
		var done: [[UInt8]] = []
		for seg in table {
			carry += try src.readExactly(at, Int(seg))
			at += Int64(seg)
			if seg < 255 {
				done.append(carry)
				carry = []
			}
		}
		pos = at
		var fresh: [[UInt8]] = []
		for d in done {
			if headers > 0 {
				headers -= 1
			} else {
				fresh.append(d)
			}
		}
		// Times of the packets of a page spread evenly up to its granule position.
		let end = granule >= 0 ? granule : lastGranule
		for (i, d) in fresh.enumerated() {
			let at = lastGranule + (end - lastGranule) * Int64(i) / Int64(max(fresh.count, 1))
			queue.append(Packet(track: 0, data: d, pts: max(at, 0), dts: max(at, 0), duration: 0, keyframe: true))
		}
		if granule >= 0 { lastGranule = granule }
		return true
	}

	func seek(to seconds: Double) throws -> Double {
		pos = 0
		carry = []
		queue = []
		queueHead = 0
		lastGranule = 0
		headers = file.tracks[0].codec == "vorbis" ? 3 : 2
		// Past the header packets: the audio starts at this page.
		while headers > 0, try page() {}
		queue = []
		queueHead = 0
		var previous = pos
		guard seconds > 0 else { return 0 }
		// Walk the pages until the one that ends after the time and start at the page before it, to warm the decoder up.
		let target = Int64(seconds * Double(rate))
		while true {
			let at = pos
			guard try page() else { break }
			if lastGranule >= target {
				pos = previous
				carry = []
				queue = []
				queueHead = 0
				return seconds
			}
			previous = at
			queue = []
			queueHead = 0
		}
		pos = previous
		return seconds
	}
}
