import Foundation

/// Uncompressed audio of WAV and similar files as Float32 samples.
nonisolated final class PCMDecoder: AudioDecoder {
	let channels: Int
	let sampleRate: Double
	private let codec: String

	init?(track: MediaTrack) {
		guard track.codec.hasPrefix("pcm_"), let c = track.channels, let r = track.sampleRate else { return nil }
		codec = track.codec
		channels = c
		sampleRate = Double(r)
		guard ["pcm_u8", "pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s24be", "pcm_s32le", "pcm_s32be", "pcm_f32le", "pcm_f32be", "pcm_f64le"].contains(codec) else { return nil }
	}

	func decode(_ packet: [UInt8]) throws -> [Float] {
		let width = Self.bytesPerSample(codec), big = codec.hasSuffix("be")
		func samples(_ value: (UInt64) -> Float) -> [Float] {
			(0..<packet.count / width).map { i in
				var v: UInt64 = 0
				for j in 0..<width { v |= UInt64(packet[i * width + (big ? width - 1 - j : j)]) << UInt64(8 * j) }
				return value(v)
			}
		}
		switch codec {
		case "pcm_u8": return samples { (Float($0) - 128) / 128 }
		case "pcm_f32le", "pcm_f32be": return samples { Float(bitPattern: UInt32(truncatingIfNeeded: $0)) }
		case "pcm_f64le": return samples { Float(Double(bitPattern: $0)) }
		default:
			let unused = UInt64(64 - width * 8), scale = Float(1 << (width * 8 - 1))
			return samples { Float(Int64(bitPattern: $0 << unused) >> Int64(unused)) / scale }
		}
	}

	static func bytesPerSample(_ codec: String) -> Int {
		codec == "pcm_u8" ? 1 : codec.contains("16") ? 2 : codec.contains("24") ? 3 : codec.contains("64") ? 8 : 4
	}
}
