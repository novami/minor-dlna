import Foundation

/// The 4-byte header of an MPEG audio frame (layers I to III).
nonisolated struct MPEGAudioHeader {
	/// MPEG version 1; the other ones (2 and 2.5) have half and quarter sample rates.
	let version1: Bool
	let layer: Int
	/// Bits per second.
	let bitrate: Int
	let sampleRate: Int
	let channels: Int
	/// Bytes of the whole frame.
	let length: Int

	/// The name of the codec, "mp1" to "mp3".
	var codec: String { "mp\(layer)" }
	var samples: Int { layer == 1 ? 384 : layer == 3 && !version1 ? 576 : 1152 }

	private static let rates = [44_100, 48_000, 32_000]
	/// kbit/s by layer, for version 1 and for the others.
	private static let kbps1 = [
		[0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
		[0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
		[0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
	]
	private static let kbps2 = [
		[0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
		[0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
		[0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
	]

	/// nil when there is no valid header at the position; free format streams count as invalid.
	init?(_ b: [UInt8], at i: Int) {
		guard i + 4 <= b.count, b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0 else { return nil }
		let version = Int(b[i + 1] >> 3) & 3, layerCode = Int(b[i + 1] >> 1) & 3
		let bitrateCode = Int(b[i + 2] >> 4), rateCode = Int(b[i + 2] >> 2) & 3
		guard version != 1, layerCode != 0, bitrateCode != 0, bitrateCode != 15, rateCode != 3 else { return nil }
		version1 = version == 3
		layer = 4 - layerCode
		sampleRate = Self.rates[rateCode] / (version == 3 ? 1 : version == 2 ? 2 : 4)
		bitrate = (version1 ? Self.kbps1 : Self.kbps2)[layer - 1][bitrateCode] * 1000
		channels = b[i + 3] >> 6 == 3 ? 1 : 2
		let padding = Int(b[i + 2] >> 1) & 1
		length = layer == 1 ? (12 * bitrate / sampleRate + padding) * 4 : (layer == 3 && !version1 ? 72 : 144) * bitrate / sampleRate + padding
	}

	/// The first frame whose successor also starts like a header, with its position.
	static func first(in b: [UInt8]) -> (header: MPEGAudioHeader, position: Int)? {
		for i in b.indices.dropLast(4) where b[i] == 0xFF {
			guard let h = MPEGAudioHeader(b, at: i), i + h.length + 2 < b.count,
			      b[i + h.length] == 0xFF, b[i + h.length + 1] & 0xE0 == 0xE0 else { continue }
			return (h, i)
		}
		return nil
	}
}

/// The header of an ADTS frame, which holds AAC.
nonisolated struct ADTSHeader {
	private let objectType: Int
	private let rateIndex: Int
	private let channelConfig: Int
	/// Bytes of the whole frame and of its header alone.
	let length: Int
	let headerLength: Int

	private static let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8000, 7350]

	/// nil when there is no valid header at the position.
	init?(_ b: [UInt8], at i: Int) {
		guard i + 7 <= b.count, b[i] == 0xFF, b[i + 1] & 0xF6 == 0xF0 else { return nil }
		objectType = Int(b[i + 2] >> 6) + 1
		rateIndex = Int(b[i + 2] >> 2) & 15
		channelConfig = Int(b[i + 2] & 1) << 2 | Int(b[i + 3] >> 6)
		length = Int(b[i + 3] & 3) << 11 | Int(b[i + 4]) << 3 | Int(b[i + 5] >> 5)
		headerLength = b[i + 1] & 1 == 0 ? 9 : 7
	}

	static func first(in b: [UInt8]) -> ADTSHeader? { b.indices.lazy.compactMap { ADTSHeader(b, at: $0) }.first }

	var sampleRate: Int? { rateIndex < Self.rates.count ? Self.rates[rateIndex] : nil }
	/// nil when the stream itself describes them.
	var channels: Int? { channelConfig == 0 ? nil : channelConfig == 7 ? 8 : channelConfig }

	/// The AudioSpecificConfig that stands for the header in other containers.
	var specificConfig: [UInt8] {
		let v = objectType << 11 | rateIndex << 7 | channelConfig << 3
		return [UInt8(v >> 8), UInt8(v & 0xFF)]
	}
}
