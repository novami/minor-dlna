import Foundation

/// Converts the packets of one audio track to another codec: decode, mix down, encode.
nonisolated final class AudioTranscoder {
	enum Target { case aac, ac3 }

	let output: MediaTrack
	private let decoder: AudioDecoder
	private let encode: ([Float], Bool) throws -> [[UInt8]]
	private let channelsIn: Int
	private let channelsOut: Int
	private let rate: Double
	private var started: Int64?
	private var emitted: Int64 = 0
	private let priming: Int64
	private let framesPerPacket: Int

	/// nil when the input cannot be decoded or the target not encoded.
	init?(input: MediaTrack, target: Target) {
		guard let dec = AudioToolboxCodec.anyDecoder(for: input) else { return nil }
		let rate = dec.sampleRate, channelsIn = dec.channels
		var t = MediaTrack(id: input.id, kind: .audio)
		switch target {
		case .aac:
			// AAC for web players and TVs is stereo.
			channelsOut = 2
			guard let enc = AudioToolboxCodec.aacEncoder(rate: rate, channels: 2, bitrate: 192_000) else { return nil }
			encode = { try enc.encode($0, flush: $1) }
			framesPerPacket = 1024
			priming = Int64(enc.primingFrames)
			t.codec = "aac"
			t.codecPrivate = enc.audioSpecificConfig
			guard !t.codecPrivate.isEmpty else { return nil }
		case .ac3:
			// Up to 5.1; the bit rate follows the number of channels.
			channelsOut = min(channelsIn, 6)
			let bitrate = [1: 192_000, 2: 256_000, 3: 384_000, 4: 384_000, 5: 448_000, 6: 640_000][channelsOut] ?? 640_000
			guard let enc = AC3Encoder(sampleRate: Int(rate), channels: channelsOut, bitrate: bitrate) else { return nil }
			encode = { enc.encode($0, flush: $1) }
			framesPerPacket = 1536
			priming = 256
			t.codec = "ac3"
		}
		decoder = dec
		self.channelsIn = channelsIn
		self.rate = rate
		t.channels = channelsOut
		t.sampleRate = Int(rate)
		t.timescale = 90_000
		t.language = input.language
		t.title = input.title
		t.isDefault = input.isDefault
		output = t
	}

	/// Packets for what one packet of the source decodes to; may be none while the encoder fills up.
	func convert(_ p: Packet, scale: Int64) throws -> [Packet] {
		if started == nil { started = MediaTime.rescale(p.pts, from: scale, to: 90_000) }
		let samples = Self.mix(try decoder.decode(p.data), from: channelsIn, to: channelsOut)
		return packets(try encode(samples, false))
	}

	/// What the encoder still holds at the end of the stream.
	func finish() throws -> [Packet] { packets(try encode([], true)) }

	private func packets(_ frames: [[UInt8]]) -> [Packet] {
		guard let start = started else { return [] }
		return frames.map { data in
			// The first frames carry the priming of the encoder: the stream is shifted back so the sound lines up.
			let at = start + (emitted * Int64(framesPerPacket) - priming) * 90_000 / Int64(rate)
			emitted += 1
			return Packet(track: 0, data: data, pts: at, dts: at, duration: Int64(framesPerPacket) * 90_000 / Int64(rate), keyframe: true)
		}
	}

	// MARK: Mixing

	/// Interleaved samples of a layout in the order of AudioToolbox (L R C LFE Ls Rs ...) mixed down or up to `to` channels.
	static func mix(_ s: [Float], from: Int, to: Int) -> [Float] {
		guard from != to, from > 0 else { return s }
		if to == 6, from > 6 {
			// 6.1 and 7.1 to 5.1: the extra surrounds join the two surround channels.
			let n = s.count / from
			var out = [Float](repeating: 0, count: n * 6)
			for f in 0..<n {
				let i = f * from
				for c in 0..<4 { out[f * 6 + c] = s[i + c] }
				if from == 7 {
					out[f * 6 + 4] = s[i + 4] + 0.7071 * s[i + 6]
					out[f * 6 + 5] = s[i + 5] + 0.7071 * s[i + 6]
				} else {
					out[f * 6 + 4] = 0.7071 * (s[i + 4] + s[i + 6])
					out[f * 6 + 5] = 0.7071 * (s[i + 5] + s[i + 7])
				}
			}
			return out
		}
		let frames = s.count / from
		var out = [Float](repeating: 0, count: frames * to)
		guard to == 2 else { return out }
		// The usual downmix: centre and surrounds at -3 dB, no LFE, as ffmpeg and most players do it.
		let c: [Float] // coefficients for L, then R, per input channel
		switch from {
		case 1: c = [1, 1]
		case 3: c = [1, 0, 0.7071, 0.7071, 0, 1] // L R C
		case 4: c = [1, 0, 0, 1, 0.7071, 0, 0, 0.7071] // L R Ls Rs
		case 5: c = [1, 0, 0, 1, 0.7071, 0.7071, 0.7071, 0, 0, 0.7071] // L R C Ls Rs
		case 6: c = [1, 0, 0, 1, 0.7071, 0.7071, 0, 0, 0.7071, 0, 0, 0.7071] // L R C LFE Ls Rs
		case 7: c = [1, 0, 0, 1, 0.7071, 0.7071, 0, 0, 0.7071, 0, 0, 0.7071, 0.5, 0.5] // L R C LFE Ls Rs Cs
		default: c = [1, 0, 0, 1, 0.7071, 0.7071, 0, 0, 0.7071, 0, 0, 0.7071, 0.7071, 0, 0, 0.7071] // L R C LFE Ls Rs Rls Rrs
		}
		for f in 0..<frames {
			var l: Float = 0, r: Float = 0
			for k in 0..<min(from, c.count / 2) { // channels past the eighth have no defined place
				let v = s[f * from + k]
				l += v * c[k * 2]
				r += v * c[k * 2 + 1]
			}
			out[f * 2] = l
			out[f * 2 + 1] = r
		}
		return out
	}
}
