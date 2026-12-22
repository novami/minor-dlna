import Foundation

/// MPEG-4 Part 2 pictures with their times, as pixel buffers for the encoder.
nonisolated final class MPEG4VideoDecoder: OwnVideoDecoder, @unchecked Sendable {
	private let decoder = MPEG4Decoder()
	private var clock = PictureClock()
	private let width: Int, height: Int

	init(track: MediaTrack, width: Int, height: Int) {
		self.width = width
		self.height = height
		// The layer header is in the setup record, or comes with the first picture.
		if !track.codecPrivate.isEmpty { _ = try? decoder.decode(track.codecPrivate) }
	}

	/// The pictures that became ready with this packet.
	func decode(_ packet: Packet) throws -> [OwnDecodedPicture] {
		clock.add(packet)
		return pictures(try decoder.decode(packet.data))
	}

	func flush() -> [OwnDecodedPicture] { pictures(decoder.flush()) }

	private func pictures(_ list: [MPEG4Picture]) -> [OwnDecodedPicture] {
		list.compactMap { p in
			let pts = clock.next()
			return OwnDecoders.pixelBuffer(y: p.y, u: p.u, v: p.v, yStride: p.width, cStride: p.width / 2, width: min(width, p.width), height: min(height, p.height))
				.map { OwnDecodedPicture(image: $0, pts: pts) }
		}
	}

	/// The headers must be of a kind the decoder knows.
	static func accepts(_ reader: PacketSource, track: Int) -> Bool {
		let decoder = MPEG4Decoder()
		let setup = reader.file.tracks[track].codecPrivate
		if !setup.isEmpty { _ = try? decoder.decode(setup) }
		var count = 0
		while !decoder.haveLayer, count < 50, let p = try? reader.next() {
			guard p.track == track else { continue }
			_ = try? decoder.decode(p.data)
			count += 1
		}
		return decoder.haveLayer
	}
}
