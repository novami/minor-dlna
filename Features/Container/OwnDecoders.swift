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
	/// Whether the stream is of a kind the decoder takes, found by reading its first packets.
	static func accepts(_ reader: PacketSource, track: Int) -> Bool
}

/// The codecs the app decodes itself.
nonisolated enum OwnDecoders {
	private static func type(_ codec: String) -> (any OwnVideoDecoder.Type)? {
		switch codec {
		case "mpeg4": MPEG4VideoDecoder.self
		case "wmv3", "vc1": VC1VideoDecoder.self
		default: nil
		}
	}

	static func handles(_ codec: String) -> Bool { type(codec) != nil }

	/// The decoder for the track, nil when it is not one of the codecs the app decodes itself.
	static func make(track: MediaTrack) -> (any OwnVideoDecoder)? {
		// Neither codec goes beyond this size, and the planes are allocated by it.
		guard let w = track.width, let h = track.height, w <= 8192, h <= 8192 else { return nil }
		return switch track.codec {
		case "mpeg4": MPEG4VideoDecoder(track: track, width: w, height: h)
		case "wmv3", "vc1": VC1VideoDecoder(track: track, width: w, height: h)
		default: nil
		}
	}

	private static let verdicts = VerdictCache()

	/// Whether the stream of the file is one the decoder for the codec takes; true for codecs of other decoders.
	static func supports(codec: String, path: String) -> Bool {
		guard let type = type(codec) else { return true }
		return verdicts.verdict(path) {
			guard let reader = try? MediaProbe.reader(path: path), let v = reader.file.firstVideo else { return false }
			return type.accepts(reader, track: v)
		}
	}

	/// Planes of 4:2:0 samples as a pixel buffer for the encoder, cut to the size the container states.
	static func pixelBuffer(y: [UInt8], u: [UInt8], v: [UInt8], yStride: Int, cStride: Int, width: Int, height: Int) -> CVPixelBuffer? {
		var buffer: CVPixelBuffer?
		let w = width & ~1, h = height & ~1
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
		copy(0, y, stride: yStride, columns: w, rows: h)
		copy(1, u, stride: cStride, columns: w / 2, rows: h / 2)
		copy(2, v, stride: cStride, columns: w / 2, rows: h / 2)
		return buffer
	}
}

/// Remembers by path which files a decoder can take: finding out means decoding their start.
nonisolated final class VerdictCache: Sendable {
	private let known = Mutex<[String: Bool]>([:])

	func verdict(_ path: String, _ find: () -> Bool) -> Bool {
		if let v = known.withLock({ $0[path] }) { return v }
		let v = find()
		known.withLock {
			if $0.count > 4096 { $0.removeAll() }
			$0[path] = v
		}
		return v
	}
}

/// Times for the pictures of a decoder: those of the packets, handed out in order.
nonisolated struct PictureClock {
	private var times: [Int64] = []
	private var last: Int64 = 0
	private var step: Int64 = 0

	mutating func add(_ packet: Packet) {
		times.insert(packet.pts, at: times.firstIndex { $0 > packet.pts } ?? times.count)
		if packet.duration > 0 { step = packet.duration }
	}

	mutating func next() -> Int64 {
		last = times.isEmpty ? last + step : times.removeFirst()
		return last
	}
}
