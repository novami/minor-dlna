import Foundation

/// Turns the video and the first audio track of a file into fragmented MP4 without re-encoding. Used by one thread at a time.
nonisolated final class FMP4Remuxer: @unchecked Sendable {
	struct Fragment {
		var data: [UInt8]
		/// Where it starts and how long it lasts, in seconds of the stream.
		var start: Double
		var duration: Double
	}

	let initSegment: [UInt8]
	private let muxer: FMP4Muxer
	private let inter: Interleaver
	/// A fragment ends at the first video keyframe after this many seconds (audio only: at the first packet).
	private let minDuration: Double
	private var runs: [[Interleaver.Item]]
	private var carried: Interleaver.Item?
	private var done = false

	/// Throws ContainerError.unsupported when a codec cannot go into MP4 as it is.
	/// colour replaces the colour description of the video, for HDR the container does not state completely.
	init(source original: PacketSource, minDuration: Double, colour: MediaTrack.Colour? = nil) throws {
		var source = original
		if original.file.tracks.contains(where: { $0.inTransportForm }) { source = try TransportToMP4(inner: original) }
		var tracks: [Int] = []
		if let v = source.file.firstVideo { tracks.append(v) }
		if let a = source.file.firstAudio { tracks.append(a) }
		var chosen = tracks.map { source.file.tracks[$0] }
		if let colour, let v = chosen.firstIndex(where: { $0.kind == .video }) { chosen[v].colour = colour }
		guard !tracks.isEmpty, let mux = FMP4Muxer(tracks: chosen) else { throw ContainerError.unsupported }
		muxer = mux
		inter = Interleaver(source: source, tracks: tracks)
		initSegment = mux.initSegment()
		// Without video there are no keyframes to cut at: fragments of a couple of seconds.
		self.minDuration = source.file.firstVideo == nil ? max(minDuration, 2) : minDuration
		runs = Array(repeating: [], count: tracks.count)
	}

	var file: MediaFile { inter.source.file }

	/// The next fragment, nil at the end of the file.
	func next() throws -> Fragment? {
		guard !done else { return nil }
		var first: Int64?
		var last: Int64 = 0
		let hasVideo = file.firstVideo != nil
		if let c = carried {
			runs[c.stream].append(c)
			first = c.dts
			carried = nil
		}
		while true {
			guard let item = try inter.next() else {
				done = true
				break
			}
			let video = file.tracks[item.packet.track].kind == .video
			if first == nil { first = item.dts }
			// Cut before a keyframe once the fragment is long enough.
			if let f = first, video == hasVideo, item.packet.keyframe, !runs.allSatisfy(\.isEmpty), Double(item.dts - f) / 90_000 >= minDuration {
				carried = item
				last = item.dts
				break
			}
			runs[item.stream].append(item)
			last = item.dts
		}
		guard let f = first, !runs.allSatisfy(\.isEmpty) else { return nil }
		let samples = runs.indices.map { i in sampleRun(runs[i], stream: i, end: carried?.dts) }
		runs = Array(repeating: [], count: runs.count)
		return Fragment(data: muxer.fragment(samples), start: Double(f) / 90_000, duration: Double(max(last - f, 0)) / 90_000)
	}

	/// Samples in the ticks of their stream; a sample lasts until the next one starts.
	private func sampleRun(_ items: [Interleaver.Item], stream: Int, end: Int64?) -> [FMP4Muxer.Sample] {
		guard !items.isEmpty else { return [] }
		let scale = Int64(muxer.streams[stream].timescale)
		func ticks(_ t: Int64) -> Int64 { MediaTime.rescale(t, from: 90_000, to: scale) }
		var out: [FMP4Muxer.Sample] = []
		for (i, x) in items.enumerated() {
			let dts = ticks(x.dts)
			let next = i + 1 < items.count ? ticks(items[i + 1].dts) : end.map { ticks($0) }
			var duration = next.map { $0 - dts } ?? 0
			if duration <= 0 {
				// The last sample of the file: its nominal length, or the one before.
				let nominal = MediaTime.rescale(x.packet.duration, from: Int64(file.tracks[x.packet.track].timescale), to: scale)
				duration = nominal > 0 ? nominal : (out.last?.duration ?? scale / 25)
			}
			out.append(FMP4Muxer.Sample(data: x.packet.data, dts: dts, pts: ticks(x.pts), duration: duration, keyframe: x.packet.keyframe))
		}
		return out
	}
}
