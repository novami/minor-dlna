import CoreVideo
import Foundation
import Synchronization

/// A picture of a decoder the app implements itself, with its time.
nonisolated struct OwnDecodedPicture: @unchecked Sendable {
	var image: CVPixelBuffer
	var pts: Int64
}

/// The decoders the app implements itself: packets in, pictures in presentation order out.
nonisolated protocol OwnVideoDecoder: AnyObject {
	func decode(_ packet: Packet) throws -> [OwnDecodedPicture]
	func flush() -> [OwnDecodedPicture]
}

/// The codecs the app decodes itself.
nonisolated enum OwnDecoders {
	static func handles(_ codec: String) -> Bool { ["mpeg4", "wmv3", "vc1"].contains(codec) }

	/// The decoder for the track, nil when it is not one of the codecs the app decodes itself.
	static func make(track: MediaTrack) -> (any OwnVideoDecoder)? {
		switch track.codec {
		case "mpeg4": return MPEG4VideoDecoder(track: track)
		case "wmv3", "vc1": return VC1VideoDecoder(track: track)
		default: return nil
		}
	}

	/// Whether the stream of the file is one the decoder for the codec takes; true for codecs of other decoders.
	static func supports(codec: String, path: String) -> Bool {
		switch codec {
		case "mpeg4": return MPEG4VideoDecoder.supports(path: path)
		case "wmv3", "vc1": return VC1VideoDecoder.supports(path: path)
		default: return true
		}
	}
}

/// MPEG-4 Part 2 pictures with their times, as pixel buffers for the encoder.
nonisolated final class MPEG4VideoDecoder: OwnVideoDecoder, @unchecked Sendable {
	typealias Decoded = OwnDecodedPicture

	private let decoder = MPEG4Decoder()
	private var times: [Int64] = []
	private var lastTime: Int64 = 0
	private var step: Int64 = 0
	private let width: Int, height: Int

	init?(track: MediaTrack) {
		guard let w = track.width, let h = track.height, w > 0, h > 0 else { return nil }
		width = w
		height = h
		// The layer header is in the setup record, or comes with the first picture.
		if !track.codecPrivate.isEmpty { _ = try? decoder.decode(track.codecPrivate) }
	}

	/// The pictures that became ready with this packet; the times are those of the packets, handed out in order.
	func decode(_ packet: Packet) throws -> [OwnDecodedPicture] {
		if let i = times.firstIndex(where: { $0 > packet.pts }) { times.insert(packet.pts, at: i) } else { times.append(packet.pts) }
		if packet.duration > 0 { step = packet.duration }
		return try pictures(decoder.decode(packet.data))
	}

	func flush() -> [OwnDecodedPicture] { pictures(decoder.flush()) }

	private func pictures(_ list: [MPEG4Picture]) -> [OwnDecodedPicture] {
		list.compactMap { picture in
			let pts = times.isEmpty ? lastTime + step : times.removeFirst()
			lastTime = pts
			guard let image = Self.pixelBuffer(picture, width: width, height: height) else { return nil }
			return OwnDecodedPicture(image: image, pts: pts)
		}
	}

	private static let verdicts = Mutex<[String: Bool]>([:])

	/// Whether the decoder takes the stream: the headers must be of a kind it decodes.
	static func supports(path: String) -> Bool {
		if let known = verdicts.withLock({ $0[path] }) { return known }
		let verdict = scan(path: path)
		verdicts.withLock {
			if $0.count > 4096 { $0.removeAll() }
			$0[path] = verdict
		}
		return verdict
	}

	private static func scan(path: String) -> Bool {
		guard let reader = try? MediaProbe.reader(path: path), let v = reader.file.firstVideo, reader.file.tracks[v].codec == "mpeg4" else { return false }
		let track = reader.file.tracks[v]
		let probe = MPEG4Decoder()
		if !track.codecPrivate.isEmpty { _ = try? probe.decode(track.codecPrivate) }
		var count = 0
		while !probe.haveLayer, count < 50, let p = try? reader.next() {
			guard p.track == v else { continue }
			_ = try? probe.decode(p.data)
			count += 1
		}
		return probe.haveLayer
	}

	private static func pixelBuffer(_ p: MPEG4Picture, width: Int, height: Int) -> CVPixelBuffer? {
		var buffer: CVPixelBuffer?
		let w = min(width, p.width) & ~1, h = min(height, p.height) & ~1
		guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8Planar, nil, &buffer) == kCVReturnSuccess, let buffer else { return nil }
		CVPixelBufferLockBaseAddress(buffer, [])
		defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
		func copy(_ plane: Int, _ source: [UInt8], stride: Int, columns: Int, rows: Int) {
			guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return }
			let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
			source.withUnsafeBufferPointer { s in
				guard let from = s.baseAddress else { return }
				for r in 0..<rows { memcpy(base + r * bytesPerRow, from + r * stride, columns) }
			}
		}
		copy(0, p.y, stride: p.width, columns: w, rows: h)
		copy(1, p.u, stride: p.width / 2, columns: w / 2, rows: h / 2)
		copy(2, p.v, stride: p.width / 2, columns: w / 2, rows: h / 2)
		return buffer
	}
}
