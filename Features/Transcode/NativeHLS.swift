import Foundation
import Synchronization

/// What fills the folder of an HLS session.
nonisolated protocol HLSWorker: AnyObject, Sendable {
	var isRunning: Bool { get }
	func stop()
}

/// Cuts a file into fragmented MP4 segments and an EVENT playlist: init.mp4, s00000.m4s and so on, and index.m3u8 rewritten after every segment.
nonisolated final class NativeHLS: HLSWorker, @unchecked Sendable {
	private let stopped = Mutex(false)
	private let ended = Mutex(false)
	var isRunning: Bool { !ended.withLock { $0 } }
	func stop() { stopped.withLock { $0 = true } }

	private static let segment = 4.0
	/// Twice real time after a burst of a minute, so a long film is not converted ahead of the player.
	private static let rate = 2.0, burst = 60.0

	/// nil when the app cannot do this file itself.
	static func start(path: String, from start: Double, hdr: HDR, video: Plan.Video? = .copy, audio: Plan.Audio? = .copy, dir: URL, finished: @escaping @Sendable () -> Void) async -> NativeHLS? {
		let prepared: FMP4Remuxer? = await withCheckedContinuation { cont in
			DispatchQueue.global(qos: .userInitiated).async {
				do {
					let (reader, _) = try NativeRemux.source(path: path, start: start, video: video, audio: audio)
					var colour: MediaTrack.Colour?
					if video == .copy, let t = hdr.transfer { colour = .init(primaries: 9, transfer: t == "smpte2084" ? 16 : 18, matrix: 9, fullRange: false) }
					cont.resume(returning: try FMP4Remuxer(source: reader, minDuration: segment, colour: colour))
				} catch {
					AppLog.transcode.debug("native hls not possible: \(String(describing: error), privacy: .public)")
					cont.resume(returning: nil)
				}
			}
		}
		guard let remuxer = prepared else { return nil }
		let worker = NativeHLS()
		DispatchQueue.global(qos: .userInitiated).async {
			worker.run(remuxer, dir: dir)
			worker.ended.withLock { $0 = true }
			finished()
		}
		return worker
	}

	private func run(_ remuxer: FMP4Remuxer, dir: URL) {
		let began = ContinuousClock.now
		var entries: [(duration: Double, name: String)] = []
		var produced = 0.0
		var target = Int(Self.segment)
		// Atomic, so a player never reads half a file.
		func write(_ bytes: [UInt8], _ name: String) throws { try Data(bytes).write(to: dir.appending(path: name), options: .atomic) }
		func playlist(end: Bool) -> [UInt8] {
			var s = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:EVENT\n"
				+ "#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"init.mp4\"\n"
			for e in entries { s += String(format: "#EXTINF:%.6f,\n", e.duration) + e.name + "\n" }
			if end { s += "#EXT-X-ENDLIST\n" }
			return Array(s.utf8)
		}
		do {
			try write(remuxer.initSegment, "init.mp4")
			while !stopped.withLock({ $0 }), let f = try remuxer.next() {
				let name = String(format: "s%05d.m4s", entries.count)
				try write(f.data, name)
				entries.append((f.duration, name))
				target = max(target, Int(f.duration.rounded(.up)))
				try write(playlist(end: false), "index.m3u8")
				produced += f.duration
				// Not further ahead of the clock than the rate allows.
				while !stopped.withLock({ $0 }), produced > Self.burst + Self.rate * seconds(ContinuousClock.now - began) {
					Thread.sleep(forTimeInterval: 0.25)
				}
			}
			if !stopped.withLock({ $0 }) { try write(playlist(end: true), "index.m3u8") }
		} catch {
			AppLog.transcode.error("hls failed: \(String(describing: error), privacy: .public)")
		}
	}

	private func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
}
