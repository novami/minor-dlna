import Foundation

/// A packet source whose first audio track is converted to another codec on the way.
nonisolated final class TranscodedSource: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let inner: PacketSource
	private let index: Int
	private let target: AudioTranscoder.Target
	private var transcoder: AudioTranscoder
	private var pending = PacketQueue()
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
			if var p = pending.pop() {
				p.track = index
				return p
			}
			if finished { return nil }
			guard let p = try inner.next() else {
				finished = true
				pending.append(contentsOf: try transcoder.finish())
				continue
			}
			guard p.track == index else { return p }
			pending.append(contentsOf: try transcoder.convert(p, scale: Int64(inner.file.tracks[index].timescale)))
		}
	}

	func seek(to seconds: Double) throws -> Double {
		let at = try inner.seek(to: seconds)
		if let t = AudioTranscoder(input: inner.file.tracks[index], target: target) { transcoder = t }
		pending.removeAll()
		finished = false
		return at
	}
}
