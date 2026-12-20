import Foundation

/// A stream of a file whose video and audio are copied: MPEG-TS for TVs or fragmented MP4 for web players, made by
/// the app's own readers and muxers.
nonisolated final class NativeRemux: @unchecked Sendable {
	enum Kind { case transportStream, fragmentedMP4 }

	/// Where the stream starts, in seconds: the keyframe at or before the requested time.
	let start: Double
	private let produce: () throws -> [UInt8]?
	private let queue = DispatchQueue(label: "remux", qos: .userInitiated)

	private init(start: Double, produce: @escaping () throws -> [UInt8]?) {
		self.start = start
		self.produce = produce
	}

	/// nil when the app cannot do this file itself (unknown container, a codec that needs converting).
	static func open(path: String, start: Double, kind: Kind = .transportStream, audio: Plan.Audio? = .copy) async -> NativeRemux? {
		await withCheckedContinuation { cont in
			DispatchQueue.global(qos: .userInitiated).async {
				do {
					var reader = try MediaProbe.reader(path: path)
					let actual = start > 0 ? try reader.seek(to: start) : 0
					if audio == .aac || audio == .ac3 {
						guard let converted = TranscodedSource(inner: reader, target: audio == .aac ? .aac : .ac3) else { throw ContainerError.unsupported }
						reader = converted
					} else if audio != .copy, audio != nil {
						throw ContainerError.unsupported
					}
					switch kind {
					case .transportStream:
						let remux = try TSRemuxer(source: reader)
						cont.resume(returning: NativeRemux(start: actual) { try remux.next() })
					case .fragmentedMP4:
						let remux = try FMP4Remuxer(source: reader, minDuration: 0)
						var sentInit = false
						cont.resume(returning: NativeRemux(start: actual) {
							if !sentInit {
								sentInit = true
								return remux.initSegment
							}
							return try remux.next()?.data
						})
					}
				} catch {
					AppLog.transcode.debug("native remux not possible: \(String(describing: error), privacy: .public)")
					cont.resume(returning: nil)
				}
			}
		}
	}

	/// The keyframe at or before the time, nil when the file is not one the app reads.
	static func keyframe(path: String, before t: Double) async -> Double? {
		await withCheckedContinuation { cont in
			DispatchQueue.global(qos: .userInitiated).async {
				cont.resume(returning: try? MediaProbe.reader(path: path).seek(to: t))
			}
		}
	}

	/// The next piece of the stream, nil at the end. Reading and muxing run off the cooperative pool.
	func next() async throws -> [UInt8]? {
		try await withCheckedThrowingContinuation { cont in
			queue.async { cont.resume(with: Result { try self.produce() }) }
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
