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
		let width = codec == "pcm_u8" ? 1 : codec.contains("16") ? 2 : codec.contains("24") ? 3 : codec.contains("64") ? 8 : 4
		let n = packet.count / width
		var out = [Float](repeating: 0, count: n)
		let big = codec.hasSuffix("be")
		for i in 0..<n {
			var v: UInt64 = 0
			for j in 0..<width { v |= UInt64(packet[i * width + (big ? width - 1 - j : j)]) << UInt64(8 * j) }
			switch codec {
			case "pcm_u8": out[i] = (Float(v) - 128) / 128
			case "pcm_f32le", "pcm_f32be": out[i] = Float(bitPattern: UInt32(truncatingIfNeeded: v))
			case "pcm_f64le": out[i] = Float(Double(bitPattern: v))
			default:
				let bits = width * 8
				let signed = Int64(bitPattern: v << UInt64(64 - bits)) >> Int64(64 - bits)
				out[i] = Float(signed) / Float(1 << (bits - 1))
			}
		}
		return out
	}
}
