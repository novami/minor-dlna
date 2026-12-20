import Foundation

/// A stream of a file whose video and audio go into MPEG-TS unchanged, made by the app's own readers and muxer.
nonisolated final class NativeRemux: @unchecked Sendable {
	/// Where the stream starts, in seconds: the keyframe at or before the requested time.
	let start: Double
	private let remuxer: TSRemuxer
	private let queue = DispatchQueue(label: "remux", qos: .userInitiated)

	private init(remuxer: TSRemuxer, start: Double) {
		self.remuxer = remuxer
		self.start = start
	}

	/// nil when the app cannot do this file itself (unknown container, a codec that needs converting).
	static func open(path: String, start: Double) async -> NativeRemux? {
		await withCheckedContinuation { cont in
			DispatchQueue.global(qos: .userInitiated).async {
				do {
					let reader = try MediaProbe.reader(path: path)
					let actual = start > 0 ? try reader.seek(to: start) : 0
					cont.resume(returning: NativeRemux(remuxer: try TSRemuxer(source: reader), start: actual))
				} catch {
					AppLog.transcode.debug("native remux not possible: \(String(describing: error), privacy: .public)")
					cont.resume(returning: nil)
				}
			}
		}
	}

	/// The next piece of the stream, nil at the end. Reading and muxing run off the cooperative pool.
	func next() async throws -> [UInt8]? {
		try await withCheckedThrowingContinuation { cont in
			queue.async { cont.resume(with: Result { try self.remuxer.next() }) }
		}
	}
}

extension Transcoder {
	/// Sends the stream to the client like stream(_:) does for ffmpeg, with the same slot and overview entry.
	func stream(native: NativeRemux, session: TranscodeSession, lease: Lease, to writer: BodyWriter) async throws {
		let title = "\(session.title) [\(session.plan) from \(Int(native.start)) s to \(session.client)]"
		track(session)
		defer {
			untrack(session.id)
			withExtendedLifetime(lease) {}
		}
		AppLog.transcode.info("transcode \(title, privacy: .private) (own muxer)")
		let began = ContinuousClock.now
		var sent = 0
		do {
			while let chunk = try await native.next() {
				do { try await writer.write(Data(chunk)) } catch {
					AppLog.transcode.info("transcode \(title, privacy: .private) stopped by client after \(sent >> 20) MB")
					return
				}
				sent += chunk.count
				try Task.checkCancellation()
			}
		} catch is CancellationError {
			return
		} catch {
			AppLog.transcode.error("transcode failed: \(String(describing: error), privacy: .public)")
			return
		}
		AppLog.transcode.info("transcode \(title, privacy: .private) finished, \(sent >> 20) MB in \(String(describing: ContinuousClock.now - began), privacy: .public)")
	}
}
