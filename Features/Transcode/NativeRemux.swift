import Foundation

/// A stream of a file whose video and audio are copied: MPEG-TS for TVs or fragmented MP4 for web players, made by
/// the app's own readers and muxers.
nonisolated final class NativeRemux: @unchecked Sendable {
	enum Kind { case transportStream, fragmentedMP4, flac }

	/// Where the stream starts, in seconds: the keyframe at or before the requested time.
	let start: Double
	private let produce: () throws -> [UInt8]?
	private let queue = DispatchQueue(label: "remux", qos: .userInitiated)

	private init(start: Double, produce: @escaping () throws -> [UInt8]?) {
		self.start = start
		self.produce = produce
	}

	/// nil when the app cannot do this file itself (unknown container, a codec that needs converting).
	static func open(path: String, start: Double, kind: Kind = .transportStream, video: Plan.Video? = .copy, audio: Plan.Audio? = .copy) async -> NativeRemux? {
		await withCheckedContinuation { cont in
			DispatchQueue.global(qos: .userInitiated).async {
				do {
					switch kind {
					case .flac:
						let (reader, actual) = try Self.source(path: path, start: start)
						cont.resume(returning: NativeRemux(start: actual, produce: try Self.flacStream(reader)))
					case .transportStream:
						let (reader, actual) = try Self.source(path: path, start: start, video: video, audio: audio)
						let remux = try TSRemuxer(source: reader)
						cont.resume(returning: NativeRemux(start: actual) { try remux.next() })
					case .fragmentedMP4:
						let (reader, actual) = try Self.source(path: path, start: start, video: video, audio: audio)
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

	/// The packets of a file from the keyframe at or before the time, converted on the way where the plan says so,
	/// and where they start.
	static func source(path: String, start: Double, video: Plan.Video? = .copy, audio: Plan.Audio? = .copy) throws -> (PacketSource, Double) {
		var reader = try MediaProbe.reader(path: path)
		let actual = start > 0 ? try reader.seek(to: start) : 0
		switch video {
		case .copy, nil: break
		case .h264, .sdr:
			guard let converted = VideoConvertedSource(inner: reader, sdr: video == .sdr) else { throw ContainerError.unsupported }
			reader = converted
		}
		switch audio {
		case .copy, nil: break
		case .aac, .ac3:
			guard let converted = TranscodedSource(inner: reader, target: audio == .aac ? .aac : .ac3) else { throw ContainerError.unsupported }
			reader = converted
		case .flac: throw ContainerError.unsupported
		}
		return (reader, actual)
	}

	/// FLAC from the first audio track of the file: the header, then frames as the samples are decoded.
	private static func flacStream(_ reader: PacketSource) throws -> () throws -> [UInt8]? {
		guard let a = reader.file.firstAudio, let decoder = AudioToolboxCodec.anyDecoder(for: reader.file.tracks[a]) else { throw ContainerError.unsupported }
		let track = reader.file.tracks[a]
		// Lossless sources keep 24 bits.
		var deep = ["pcm_s24le", "pcm_s24be", "pcm_s32le", "pcm_s32be", "pcm_f32le"].contains(track.codec)
		if track.codec == "flac", track.codecPrivate.count > 21 {
			// Bits per sample of the STREAMINFO block.
			deep = ((Int(track.codecPrivate[20] & 1) << 4 | Int(track.codecPrivate[21] >> 4)) + 1) > 16
		}
		guard let encoder = FlacEncoder(sampleRate: Int(decoder.sampleRate), channels: decoder.channels, bitsPerSample: deep ? 24 : 16) else { throw ContainerError.unsupported }
		var sentHeader = false, finished = false
		return {
			if !sentHeader {
				sentHeader = true
				return encoder.header
			}
			while !finished {
				guard let p = try reader.next() else {
					finished = true
					let rest = encoder.encode([], flush: true).flatMap { $0 }
					return rest.isEmpty ? nil : rest
				}
				guard p.track == a else { continue }
				let frames = encoder.encode(try decoder.decode(p.data)).flatMap { $0 }
				if !frames.isEmpty { return frames }
			}
			return nil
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
	/// Sends the stream to the client like the other streams, with the same slot and overview entry.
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
