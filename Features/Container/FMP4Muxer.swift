import Foundation

/// Writes fragmented MP4: an initialisation segment and movie fragments with the samples of every track.
nonisolated final class FMP4Muxer {
	struct Stream {
		let track: MediaTrack
		/// Ticks per second of the samples of this stream.
		let timescale: Int
		let id: Int
	}

	/// One sample of a fragment, in the ticks of its stream.
	struct Sample {
		var data: [UInt8]
		var dts: Int64
		var pts: Int64
		var duration: Int64
		var keyframe: Bool
	}

	let streams: [Stream]
	private var sequence = 0

	/// nil when a codec cannot be carried in MP4 as it is.
	init?(tracks: [MediaTrack]) {
		var out: [Stream] = []
		for (i, t) in tracks.enumerated() {
			guard Self.entry(t, id: i + 1) != nil else { return nil }
			out.append(Stream(track: t, timescale: t.kind == .video ? 90_000 : max(t.sampleRate ?? 48_000, 1), id: i + 1))
		}
		guard !out.isEmpty else { return nil }
		streams = out
	}

	/// Whether the codec has a sample entry here.
	static func supports(_ t: MediaTrack) -> Bool { entry(t, id: 1) != nil }

	// MARK: Boxes

	private static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
		u32(payload.count + 8) + Array(type.utf8) + payload
	}

	private static func full(_ type: String, _ version: Int, _ flags: Int, _ payload: [UInt8]) -> [UInt8] {
		box(type, [UInt8(version), UInt8(flags >> 16 & 0xFF), UInt8(flags >> 8 & 0xFF), UInt8(flags & 0xFF)] + payload)
	}

	private static func u16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
	private static func u32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
	private static func u64(_ v: Int64) -> [UInt8] { u32(Int(v >> 32 & 0xFFFF_FFFF)) + u32(Int(v & 0xFFFF_FFFF)) }

	private static let identity: [UInt8] = u32(0x10000) + u32(0) + u32(0) + u32(0) + u32(0x10000) + u32(0) + u32(0) + u32(0) + u32(0x4000_0000)

	// MARK: Sample entries

	/// The sample description of a track, nil for codecs MP4 players do not take from this muxer.
	private static func entry(_ t: MediaTrack, id: Int) -> [UInt8]? {
		switch t.codec {
		case "h264" where !t.codecPrivate.isEmpty: return visual("avc1", t, config: box("avcC", t.codecPrivate))
		case "hevc" where !t.codecPrivate.isEmpty: return visual("hvc1", t, config: box("hvcC", t.codecPrivate))
		case "aac" where !t.codecPrivate.isEmpty: return audio("mp4a", t, config: esds(t.codecPrivate, oti: 0x40, id: id))
		case "mp3": return audio("mp4a", t, config: esds([], oti: 0x6B, id: id))
		default: return nil
		}
	}

	private static func visual(_ type: String, _ t: MediaTrack, config: [UInt8]) -> [UInt8] {
		var colour: [UInt8] = []
		if let c = t.colour, c.transfer > 2 || c.primaries > 2 {
			colour = box("colr", Array("nclx".utf8) + u16(c.primaries) + u16(c.transfer) + u16(c.matrix) + [c.fullRange ? 0x80 : 0])
		}
		let body = [UInt8](repeating: 0, count: 6) + u16(1) + [UInt8](repeating: 0, count: 16) + u16(t.width ?? 0) + u16(t.height ?? 0)
			+ u32(0x0048_0000) + u32(0x0048_0000) + u32(0) + u16(1) + [UInt8](repeating: 0, count: 32) + u16(0x18) + u16(0xFFFF) + config + colour
		return box(type, body)
	}

	private static func audio(_ type: String, _ t: MediaTrack, config: [UInt8]) -> [UInt8] {
		let rate = min(t.sampleRate ?? 48_000, 65_535)
		let body = [UInt8](repeating: 0, count: 6) + u16(1) + [UInt8](repeating: 0, count: 8) + u16(t.channels ?? 2) + u16(16) + u16(0) + u16(0) + u32(rate << 16) + config
		return box(type, body)
	}

	private static func esds(_ asc: [UInt8], oti: Int, id: Int) -> [UInt8] {
		func desc(_ tag: Int, _ b: [UInt8]) -> [UInt8] { [UInt8(tag), 0x80, 0x80, 0x80, UInt8(b.count)] + b }
		let specific = asc.isEmpty ? [] : desc(5, asc)
		let config = desc(4, [UInt8(oti), 0x15] + [0, 0, 0] + u32(0) + u32(0) + specific)
		return full("esds", 0, 0, desc(3, u16(id) + [0] + config + desc(6, [2])))
	}

	// MARK: Initialisation segment

	func initSegment() -> [UInt8] {
		let ftyp = Self.box("ftyp", Array("isom".utf8) + Self.u32(0x200) + Array("isomiso6iso2mp41".utf8))
		let mvhd = Self.full("mvhd", 0, 0, Self.u32(0) + Self.u32(0) + Self.u32(1000) + Self.u32(0) + Self.u32(0x10000) + Self.u16(0x100)
			+ [UInt8](repeating: 0, count: 10) + Self.identity + [UInt8](repeating: 0, count: 24) + Self.u32(streams.count + 1))
		var moov = mvhd
		for s in streams { moov += trak(s) }
		moov += Self.box("mvex", streams.flatMap { Self.full("trex", 0, 0, Self.u32($0.id) + Self.u32(1) + Self.u32(0) + Self.u32(0) + Self.u32(0)) })
		return ftyp + Self.box("moov", moov)
	}

	private func trak(_ s: Stream) -> [UInt8] {
		let t = s.track
		let video = t.kind == .video
		let tkhd = Self.full("tkhd", 0, 7, Self.u32(0) + Self.u32(0) + Self.u32(s.id) + Self.u32(0) + Self.u32(0) + [UInt8](repeating: 0, count: 8)
			+ Self.u16(0) + Self.u16(0) + Self.u16(video ? 0 : 0x100) + Self.u16(0) + Self.identity + Self.u32((t.width ?? 0) << 16) + Self.u32((t.height ?? 0) << 16))
		let mdhd = Self.full("mdhd", 0, 0, Self.u32(0) + Self.u32(0) + Self.u32(s.timescale) + Self.u32(0) + Self.u16(0x55C4) + Self.u16(0))
		let hdlr = Self.full("hdlr", 0, 0, Self.u32(0) + Array((video ? "vide" : "soun").utf8) + [UInt8](repeating: 0, count: 12) + Array((video ? "VideoHandler" : "SoundHandler").utf8) + [0])
		let media = video ? Self.full("vmhd", 0, 1, [UInt8](repeating: 0, count: 8)) : Self.full("smhd", 0, 0, [UInt8](repeating: 0, count: 4))
		let dinf = Self.box("dinf", Self.full("dref", 0, 0, Self.u32(1) + Self.full("url ", 0, 1, [])))
		let empty = Self.full("stts", 0, 0, Self.u32(0)) + Self.full("stsc", 0, 0, Self.u32(0)) + Self.full("stsz", 0, 0, Self.u32(0) + Self.u32(0)) + Self.full("stco", 0, 0, Self.u32(0))
		let stsd = Self.full("stsd", 0, 0, Self.u32(1) + (Self.entry(t, id: s.id) ?? []))
		let minf = Self.box("minf", media + dinf + Self.box("stbl", stsd + empty))
		return Self.box("trak", tkhd + Self.box("mdia", mdhd + hdlr + minf))
	}

	// MARK: Fragments

	/// A movie fragment with the samples of each stream (in stream order, possibly none) in one data box.
	func fragment(_ samples: [[Sample]]) -> [UInt8] {
		sequence += 1
		var trafs: [[UInt8]] = []
		var holes: [Int] = [] // where the data offset of each trun sits inside its traf
		var starts: [Int] = [] // where the samples of each traf begin in the data box
		var payload: [UInt8] = []
		for (i, run) in samples.enumerated() where !run.isEmpty {
			let tfhd = Self.full("tfhd", 0, 0x020000, Self.u32(streams[i].id))
			let tfdt = Self.full("tfdt", 1, 0, Self.u64(run[0].dts))
			var body = Self.u32(run.count) + Self.u32(0)
			for x in run {
				body += Self.u32(Int(x.duration)) + Self.u32(x.data.count) + Self.u32(x.keyframe ? 0x0200_0000 : 0x0101_0000)
					+ Self.u32(Int(truncatingIfNeeded: x.pts - x.dts))
			}
			// Duration, size, flags and composition offset of every sample, preceded by the data offset.
			trafs.append(Self.box("traf", tfhd + tfdt + Self.full("trun", 1, 0x000F01, body)))
			holes.append(8 + tfhd.count + tfdt.count + 8 + 4 + 4)
			starts.append(payload.count)
			for x in run { payload += x.data }
		}
		let mfhd = Self.full("mfhd", 0, 0, Self.u32(sequence))
		var moof = Self.box("moof", mfhd + trafs.flatMap { $0 })
		// The offsets count from the start of the moof, past the 8-byte header of the data box.
		var at = 8 + mfhd.count
		for (k, traf) in trafs.enumerated() {
			moof.replaceSubrange(at + holes[k]..<at + holes[k] + 4, with: Self.u32(moof.count + 8 + starts[k]))
			at += traf.count
		}
		return moof + Self.box("mdat", payload)
	}
}
