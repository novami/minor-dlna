import Foundation

/// Turns the video and the first audio track of a file into an MPEG transport stream without re-encoding.
nonisolated final class TSRemuxer {
	private let muxer: TSMuxer
	private let inter: Interleaver
	private var annexB: Bitstream.AnnexB?
	private var adts: Bitstream.ADTS?
	private static let chunk = 96 << 10

	/// Throws ContainerError.unsupported when a codec cannot go into MPEG-TS without conversion.
	init(source: PacketSource) throws {
		var tracks: [Int] = []
		if let v = source.file.firstVideo { tracks.append(v) }
		if let a = source.file.firstAudio { tracks.append(a) }
		guard !tracks.isEmpty, let mux = TSMuxer(selected: tracks.map { ($0, source.file.tracks[$0].codec) }) else { throw ContainerError.unsupported }
		muxer = mux
		inter = Interleaver(source: source, tracks: tracks)
		for t in tracks.map({ source.file.tracks[$0] }) where !t.inTransportForm {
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

	var file: MediaFile { inter.source.file }

	/// Next piece of the stream, nil when the file is done.
	func next() throws -> [UInt8]? {
		var out: [UInt8] = []
		while out.count < Self.chunk {
			guard let item = try inter.next() else { break }
			let p = item.packet
			let track = inter.source.file.tracks[p.track]
			var payload = p.data
			if track.kind == .video, let a = annexB {
				guard let converted = a.convert(p.data, keyframe: p.keyframe) else { continue }
				payload = converted
			} else if let a = adts, track.codec == "aac" {
				guard let wrapped = a.wrap(p.data) else { continue }
				payload = wrapped
			}
			out += muxer.write(stream: item.stream, payload: payload, pts: item.pts, dts: item.dts, keyframe: p.keyframe)
		}
		return out.isEmpty ? nil : out
	}
}
