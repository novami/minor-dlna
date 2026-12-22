import Foundation

/// VC-1 (Windows Media Video 9 and SMPTE VC-1) pictures with their times, as pixel buffers for the encoder.
nonisolated final class VC1VideoDecoder: OwnVideoDecoder, @unchecked Sendable {
	private let decoder = VC1Decoder()
	private var clock = PictureClock()
	private let width: Int, height: Int

	init(track: MediaTrack, width: Int, height: Int) {
		self.width = width
		self.height = height
		// The advanced profile can bring its sequence header with the first pictures instead of the setup record.
		try? decoder.configure(codecPrivate: track.codecPrivate, width: width, height: height)
	}

	/// The pictures that became ready with this packet.
	func decode(_ packet: Packet) throws -> [OwnDecodedPicture] {
		clock.add(packet)
		return pictures(try decoder.decode(packet.data))
	}

	func flush() -> [OwnDecodedPicture] { pictures(decoder.flush()) }

	private func pictures(_ list: [VC1Frame]) -> [OwnDecodedPicture] {
		list.compactMap { f in
			let pts = clock.next()
			return OwnDecoders.pixelBuffer(y: f.y, u: f.u, v: f.v, yStride: f.yStride, cStride: f.cStride, width: min(width, f.width), height: min(height, f.height))
				.map { OwnDecodedPicture(image: $0, pts: pts) }
		}
	}

	/// The first pictures must be of a kind the decoder knows (no resolution scaling).
	static func accepts(_ reader: PacketSource, track: Int) -> Bool {
		guard let decoder = OwnDecoders.make(track: reader.file.tracks[track]) else { return false }
		var shown = 0
		var fed = 0
		while shown < 12, fed < 200, let p = try? reader.next() {
			guard p.track == track else { continue }
			fed += 1
			do {
				shown += try decoder.decode(p).count
			} catch VC1Error.unsupported {
				return false
			} catch {
				continue
			}
		}
		return shown > 0
	}
}
