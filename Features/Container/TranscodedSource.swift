import Foundation

/// A packet source whose first audio track is converted to another codec on the way.
nonisolated final class TranscodedSource: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let inner: PacketSource
	private let index: Int
	private let target: AudioTranscoder.Target
	private var transcoder: AudioTranscoder
	private var pending: [Packet] = []
	private var pendingHead = 0
	private var finished = false

	/// nil when the file has no audio or the system codecs cannot do the conversion.
	init?(inner: PacketSource, target: AudioTranscoder.Target) {
		guard let a = inner.file.firstAudio, let t = AudioTranscoder(input: inner.file.tracks[a], target: target) else { return nil }
		self.inner = inner
		self.target = target
		index = a
		transcoder = t
		var f = inner.file
		f.tracks[a] = t.output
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
				pending = try transcoder.finish().map { retarget($0) }
				continue
			}
			if p.track == index {
				pending = try transcoder.convert(p, scale: Int64(inner.file.tracks[index].timescale)).map { retarget($0) }
			} else {
				return p
			}
		}
	}

	private func retarget(_ p: Packet) -> Packet {
		var q = p
		q.track = index
		return q
	}

	func seek(to seconds: Double) throws -> Double {
		let at = try inner.seek(to: seconds)
		if let t = AudioTranscoder(input: inner.file.tracks[index], target: target) { transcoder = t }
		pending = []
		pendingHead = 0
		finished = false
		return at
	}
}
