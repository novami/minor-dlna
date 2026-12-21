import CoreVideo
import Foundation
import Synchronization

/// VC-1 (Windows Media Video 9 and SMPTE VC-1) pictures with their times, as pixel buffers for the encoder.
nonisolated final class VC1VideoDecoder: OwnVideoDecoder, @unchecked Sendable {
	private let decoder = VC1Decoder()
	private var times: [Int64] = []
	private var lastTime: Int64 = 0
	private var step: Int64 = 0
	private let width: Int, height: Int

	init?(track: MediaTrack) {
		guard let w = track.width, let h = track.height, w > 0, h > 0, ["wmv3", "vc1"].contains(track.codec) else { return nil }
		width = w
		height = h
		// The advanced profile can bring its sequence header with the first pictures instead of the setup record.
		try? decoder.configure(codecPrivate: [UInt8](track.codecPrivate), width: w, height: h)
	}

	/// The pictures that became ready with this packet; the times are those of the packets, handed out in order.
	func decode(_ packet: Packet) throws -> [OwnDecodedPicture] {
		if let i = times.firstIndex(where: { $0 > packet.pts }) { times.insert(packet.pts, at: i) } else { times.append(packet.pts) }
		if packet.duration > 0 { step = packet.duration }
		return pictures(try decoder.decode([UInt8](packet.data)))
	}

	func flush() -> [OwnDecodedPicture] { pictures(decoder.flush()) }

	private func pictures(_ list: [VC1Frame]) -> [OwnDecodedPicture] {
		list.compactMap { frame in
			let pts = times.isEmpty ? lastTime + step : times.removeFirst()
			lastTime = pts
			guard let image = Self.pixelBuffer(frame, width: width, height: height) else { return nil }
			return OwnDecodedPicture(image: image, pts: pts)
		}
	}

	private static let verdicts = Mutex<[String: Bool]>([:])

	/// Whether the decoder takes the stream: the first pictures must be of a kind it decodes (not interlaced, no resolution scaling).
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
		guard let reader = try? MediaProbe.reader(path: path), let v = reader.file.firstVideo, let probe = VC1VideoDecoder(track: reader.file.tracks[v]) else { return false }
		var shown = 0
		var fed = 0
		while shown < 12, fed < 200, let p = try? reader.next() {
			guard p.track == v else { continue }
			fed += 1
			do {
				shown += try probe.decode(p).count
			} catch VC1Error.unsupported {
				return false
			} catch {
				continue
			}
		}
		return shown > 0
	}

	private static func pixelBuffer(_ f: VC1Frame, width: Int, height: Int) -> CVPixelBuffer? {
		var buffer: CVPixelBuffer?
		let w = min(width, f.width) & ~1, h = min(height, f.height) & ~1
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
		copy(0, f.y, stride: f.yStride, columns: w, rows: h)
		copy(1, f.u, stride: f.cStride, columns: w / 2, rows: h / 2)
		copy(2, f.v, stride: f.cStride, columns: w / 2, rows: h / 2)
		return buffer
	}
}
