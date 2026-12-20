import Foundation
import Synchronization

/// What fills the folder of an HLS session: ffmpeg or the app's own segmenter.
nonisolated protocol HLSWorker: AnyObject, Sendable {
	var isRunning: Bool { get }
	func stop()
}

nonisolated final class ProcessWorker: HLSWorker, @unchecked Sendable {
	private let process: Process
	init(_ process: Process) { self.process = process }
	var isRunning: Bool { process.isRunning }
	func stop() { if process.isRunning { process.terminate() } }
}

/// Cuts a file whose video and audio are copied into fragmented MP4 segments and an EVENT playlist, as ffmpeg's
/// hls muxer does: init.mp4, s00000.m4s and so on, and index.m3u8 rewritten after every segment.
nonisolated final class NativeHLS: HLSWorker, @unchecked Sendable {
	private let stopped = Mutex(false)
	private let ended = Mutex(false)
	var isRunning: Bool { !ended.withLock { $0 } }
	func stop() { stopped.withLock { $0 = true } }

	private static let segment = 4.0
	/// Like ffmpeg's -readrate 2 with a burst of a minute, so a long film is not converted ahead of the player.
	private static let rate = 2.0, burst = 60.0

	/// nil when the app cannot do this file itself.
	static func start(path: String, from start: Double, hdr: HDR, video: Plan.Video? = .copy, audio: Plan.Audio? = .copy, dir: URL, finished: @escaping @Sendable () -> Void) async -> NativeHLS? {
		let prepared: (FMP4Remuxer, Double)? = await withCheckedContinuation { cont in
			DispatchQueue.global(qos: .userInitiated).async {
				do {
					var reader = try MediaProbe.reader(path: path)
					let at = start > 0 ? try reader.seek(to: start) : 0
					if video == .h264 || video == .sdr {
						guard let converted = VideoConvertedSource(inner: reader, sdr: video == .sdr) else { throw ContainerError.unsupported }
						reader = converted
					}
					if audio == .aac {
						guard let converted = TranscodedSource(inner: reader, target: .aac) else { throw ContainerError.unsupported }
						reader = converted
					}
					var colour: MediaTrack.Colour?
					if video == .copy, let t = hdr.transfer { colour = .init(primaries: 9, transfer: t == "smpte2084" ? 16 : 18, matrix: 9, fullRange: false) }
					cont.resume(returning: (try FMP4Remuxer(source: reader, minDuration: segment, colour: colour), at))
				} catch {
					AppLog.transcode.debug("native hls not possible: \(String(describing: error), privacy: .public)")
					cont.resume(returning: nil)
				}
			}
		}
		guard let (remuxer, _) = prepared else { return nil }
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
		func write(_ bytes: [UInt8], _ name: String) throws {
			// Written under another name first, so a player never reads half a file.
			let tmp = dir.appending(path: name + ".tmp")
			try Data(bytes).write(to: tmp)
			try FileManager.default.moveItem(at: tmp, to: dir.appending(path: name))
		}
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
				// The playlist is replaced in one step as well.
				let tmp = dir.appending(path: "index.m3u8.tmp")
				try Data(playlist(end: false)).write(to: tmp)
				_ = try FileManager.default.replaceItemAt(dir.appending(path: "index.m3u8"), withItemAt: tmp)
				produced += f.duration
				// Not further ahead of the clock than the rate allows.
				while !stopped.withLock({ $0 }), produced > Self.burst + Self.rate * seconds(ContinuousClock.now - began) {
					Thread.sleep(forTimeInterval: 0.25)
				}
			}
			if !stopped.withLock({ $0 }) {
				let tmp = dir.appending(path: "index.m3u8.tmp")
				try Data(playlist(end: true)).write(to: tmp)
				_ = try FileManager.default.replaceItemAt(dir.appending(path: "index.m3u8"), withItemAt: tmp)
			}
		} catch {
			AppLog.transcode.error("hls failed: \(String(describing: error), privacy: .public)")
		}
	}

	private func seconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
}
