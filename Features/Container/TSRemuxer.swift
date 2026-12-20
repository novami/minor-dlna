import Foundation

/// Turns the video and the first audio track of a file into an MPEG transport stream without re-encoding.
nonisolated final class TSRemuxer {
	private struct Item {
		var stream: Int
		var payload: [UInt8]
		var pts: Int64
		var dts: Int64
		var keyframe: Bool
	}

	private let source: PacketSource
	private let muxer: TSMuxer
	private let selected: [Int] // track indices, in muxer stream order
	private var annexB: Bitstream.AnnexB?
	private var adts: Bitstream.ADTS?
	private var queues: [[Item]]
	private var heads: [Int]
	private var finished = false
	private var decode = DecodeTimes<Packet>()
	private var offset: Int64?
	private var queued = 0
	private static let chunk = 96 << 10
	/// Beyond this much buffered data a silent track no longer holds the others back.
	private static let maxQueued = 24 << 20

	/// Throws ContainerError.unsupported when a codec cannot go into MPEG-TS without conversion.
	init(source: PacketSource) throws {
		self.source = source
		var tracks: [Int] = []
		if let v = source.file.firstVideo { tracks.append(v) }
		if let a = source.file.firstAudio { tracks.append(a) }
		guard !tracks.isEmpty, let mux = TSMuxer(selected: tracks.map { ($0, source.file.tracks[$0].codec) }) else { throw ContainerError.unsupported }
		muxer = mux
		selected = tracks
		queues = Array(repeating: [], count: tracks.count)
		heads = Array(repeating: 0, count: tracks.count)
		for t in tracks.map({ source.file.tracks[$0] }) {
			if t.kind == .video, t.codec == "h264" || t.codec == "hevc" {
				guard let a = Bitstream.AnnexB(codec: t.codec, config: t.codecPrivate) else { throw ContainerError.unsupported }
				annexB = a
			}
			if t.kind == .audio, t.codec == "aac" {
				guard let a = Bitstream.ADTS(config: t.codecPrivate) else { throw ContainerError.unsupported }
				adts = a
			}
		}
	}

	var file: MediaFile { source.file }

	/// Next piece of the stream, nil when the file is done.
	func next() throws -> [UInt8]? {
		var out: [UInt8] = []
		while out.count < Self.chunk {
			guard let item = try pop() else { break }
			let base = offset ?? 0
			out += muxer.write(stream: item.stream, payload: item.payload, pts: item.pts + base, dts: item.dts + base, keyframe: item.keyframe)
		}
		return out.isEmpty ? nil : out
	}

	private func head(_ s: Int) -> Item? { heads[s] < queues[s].count ? queues[s][heads[s]] : nil }

	/// The item with the earliest decode time, once every track has shown what comes next.
	private func pop() throws -> Item? {
		while true {
			let ready = (0..<selected.count).map { head($0) }
			if finished || ready.allSatisfy({ $0 != nil }) || queued > Self.maxQueued {
				guard let best = ready.enumerated().compactMap({ i, h in h.map { (i, $0) } }).min(by: { $0.1.dts < $1.1.dts }) else { return nil }
				if offset == nil { offset = -(ready.compactMap { $0?.dts }.min() ?? 0) }
				heads[best.0] += 1
				queued -= best.1.payload.count
				if heads[best.0] > 4096 {
					queues[best.0].removeFirst(heads[best.0])
					heads[best.0] = 0
				}
				return best.1
			}
			try pump()
		}
	}

	/// Reads one more packet from the file.
	private func pump() throws {
		guard let p = try source.next() else {
			finished = true
			for (p, pts, dts) in decode.finish() { enqueue(0, p, pts: pts, dts: dts) }
			return
		}
		guard let s = selected.firstIndex(of: p.track) else { return }
		let track = source.file.tracks[p.track]
		let scale = Int64(track.timescale)
		func ticks(_ t: Int64) -> Int64 { (t * 90_000 + (t < 0 ? -scale / 2 : scale / 2)) / scale }
		let pts = ticks(p.pts)
		if track.kind == .video {
			if let d = p.dts {
				enqueue(s, p, pts: pts, dts: ticks(d))
			} else {
				for (q, qpts, qdts) in decode.add(p, pts: pts) { enqueue(0, q, pts: qpts, dts: qdts) }
			}
		} else {
			enqueue(s, p, pts: pts, dts: pts)
		}
	}

	private func enqueue(_ s: Int, _ p: Packet, pts: Int64, dts: Int64) {
		var payload = p.data
		let track = source.file.tracks[p.track]
		if track.kind == .video, let a = annexB {
			guard let converted = a.convert(p.data, keyframe: p.keyframe) else { return }
			payload = converted
		} else if let a = adts, track.codec == "aac" {
			payload = a.wrap(p.data)
		}
		queues[s].append(Item(stream: s, payload: payload, pts: pts, dts: dts, keyframe: p.keyframe))
		queued += payload.count
	}
}
