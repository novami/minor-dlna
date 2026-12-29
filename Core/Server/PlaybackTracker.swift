import Foundation
import Synchronization

/// Told by the server how much of a response the client took.
nonisolated protocol TransferObserver: Sendable {
	func sent(_ bytes: Int)
	func ended()
}

/// Estimates how far a TV is in a video started from its own menu. DLNA does not tell it, only the downloading is seen.
/// The TV downloads ahead, so the time played counts, and never past what it has downloaded.
nonisolated final class PlaybackTracker: Sendable {
	/// Less is a look at the file, not watching.
	static let minPlayed = 60.0
	/// A player with a full buffer takes nothing for a while, a longer break is a pause.
	static let maxGap = 60.0
	static let saveEvery = 30.0
	/// No player is so far ahead, this is a copy of the file.
	static let maxAhead = 15 * 60.0

	struct Video: Sendable {
		var client: String
		var path: String
		/// Seconds.
		var duration: Double
	}

	private struct Key: Hashable { var client, path: String }

	private struct Stream {
		var from: Double
		/// Of the file, nil for a converted stream, whose size says nothing about the time.
		var secondsPerByte: Double?
		var bytes = 0.0
		var downloadedFrom: Double
		var played = 0.0
		var last: Double

		var downloaded: Double? { secondsPerByte.map { downloadedFrom + bytes * $0 } }
		var position: Double { min(from + played, downloaded ?? .infinity) }
	}

	private struct Viewing {
		var streams: [UUID: Stream] = [:]
		/// The stream the player took data from last. Others only read the index of the file or wait forgotten.
		var current: UUID?
		/// Of the last ended current stream.
		var stopped: Stream?
		var played = 0.0
		var saved = 0.0
		var touched = 0.0
	}

	private struct State {
		var viewings: [Key: Viewing] = [:]
		/// TVs that tell the position themselves.
		var precise: Set<String> = []
	}

	private let state = Mutex(State())
	private let now: @Sendable () -> Double
	/// Path, position and duration in seconds, and whether the playback stopped.
	private let save: @Sendable (PlaybackTracker, Video, Double, Bool) -> Void

	init(now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
	     save: @escaping @Sendable (PlaybackTracker, Video, Double, Bool) -> Void) {
		self.now = now
		self.save = save
	}

	func ignore(client: String) { _ = state.withLock { $0.precise.insert(client) } }

	/// A stream that starts at a second of the video.
	func begin(_ video: Video, from start: Double, secondsPerByte: Double?) -> any TransferObserver {
		let id = UUID(), key = Key(client: video.client, path: video.path), t = now()
		state.withLock { s in
			if s.viewings.count > 50 { s.viewings = s.viewings.filter { !$0.value.streams.isEmpty || t - $0.value.touched < 3600 } }
			var v = s.viewings[key] ?? Viewing()
			var stream = Stream(from: start, secondsPerByte: secondsPerByte, downloadedFrom: start, last: t)
			// After a pause the TV asks for what follows its buffer, the picture is still where it was.
			if let old = v.stopped, let end = old.downloaded, (old.position...(end + 1)).contains(start) { stream.from = old.position }
			v.streams[id] = stream
			v.touched = t
			s.viewings[key] = v
		}
		return Observer(tracker: self, video: video, key: key, id: id)
	}

	/// True while the client downloads the video.
	func isActive(_ video: Video) -> Bool {
		state.withLock { $0.viewings[Key(client: video.client, path: video.path)]?.streams.isEmpty == false }
	}

	private func update(_ video: Video, _ key: Key, _ id: UUID, bytes: Int, ended: Bool) {
		let t = now()
		let position = state.withLock { s -> Double? in
			guard var v = s.viewings[key], var stream = v.streams[id] else { return nil }
			let wasCurrent = v.current == id
			if !ended { v.current = id }
			if wasCurrent || !ended {
				let step = min(t - stream.last, Self.maxGap)
				stream.played += step
				v.played += step
			}
			stream.last = t
			stream.bytes += Double(bytes)
			v.touched = t
			v.streams[id] = ended ? nil : stream
			defer { s.viewings[key] = v }
			guard v.current == id else { return nil }
			if ended { v.stopped = stream }
			guard v.played >= Self.minPlayed, stream.played >= 5, ended || t - v.saved >= Self.saveEvery, !s.precise.contains(key.client),
			      (stream.downloaded ?? 0) - stream.position < Self.maxAhead else { return nil }
			v.saved = t
			return min(stream.position, video.duration)
		}
		if let position { save(self, video, position, ended) }
	}

	private struct Observer: TransferObserver {
		let tracker: PlaybackTracker
		let video: Video
		let key: Key
		let id: UUID
		func sent(_ bytes: Int) { tracker.update(video, key, id, bytes: bytes, ended: false) }
		func ended() { tracker.update(video, key, id, bytes: 0, ended: true) }
	}
}
