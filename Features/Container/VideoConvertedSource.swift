import Foundation

/// A packet source whose first video track is converted to H.264 on the way.
nonisolated final class VideoConvertedSource: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let inner: PacketSource
	private let index: Int
	private let sdr: Bool
	private var transcoder: VideoTranscoder
	private var pending: [Packet] = []
	private var pendingHead = 0
	private var finished = false
	/// Decode times for containers that state only presentation times: the decoder needs them to put the pictures in order.
	private var times = DecodeTimes<Packet>()

	/// nil when the file has no video or VideoToolbox cannot decode its codec.
	init?(inner: PacketSource, sdr: Bool) {
		guard let v = inner.file.firstVideo, let t = VideoTranscoder(input: inner.file.tracks[v], trackIndex: v, sdr: sdr) else { return nil }
		self.inner = inner
		self.sdr = sdr
		index = v
		transcoder = t
		var f = inner.file
		f.tracks[v] = t.output
		file = f
	}

	func next() throws -> Packet? {
		while true {
			if pendingHead < pending.count {
				defer { pendingHead += 1 }
				return pending[pendingHead]
			}
			pending.removeAll(keepingCapacity: true)
			pendingHead = 0
			if finished { return nil }
			guard let p = try inner.next() else {
				finished = true
				pending = try times.finish().flatMap { try transcoder.convert(stamped($0), scale: scale) } + transcoder.finish()
				continue
			}
			if p.track == index {
				if p.dts != nil {
					pending = try transcoder.convert(p, scale: scale)
				} else {
					pending = try times.add(p, pts: p.pts).flatMap { try transcoder.convert(stamped($0), scale: scale) }
				}
			} else {
				return p
			}
		}
	}

	private var scale: Int64 { Int64(inner.file.tracks[index].timescale) }

	private func stamped(_ x: (Packet, Int64, Int64)) -> Packet {
		var p = x.0
		p.dts = x.2
		return p
	}

	func seek(to seconds: Double) throws -> Double {
		let at = try inner.seek(to: seconds)
		if let t = VideoTranscoder(input: inner.file.tracks[index], trackIndex: index, sdr: sdr) { transcoder = t }
		pending = []
		pendingHead = 0
		finished = false
		times = DecodeTimes<Packet>()
		return at
	}
}
