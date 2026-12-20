import Foundation

/// Converts the packets of one audio track to another codec: decode, mix down, encode.
nonisolated final class AudioTranscoder {
	enum Target { case aac }

	let output: MediaTrack
	private let decoder: AudioToolboxCodec
	private let encoder: AudioToolboxCodec
	private let channelsIn: Int
	private let channelsOut: Int
	private let rate: Double
	private var started: Int64?
	private var emitted: Int64 = 0
	private let priming: Int64
	private let framesPerPacket = 1024

	/// nil when the input cannot be decoded or the target not encoded by the system codecs.
	init?(input: MediaTrack, target: Target) {
		guard let dec = AudioToolboxCodec.decoder(for: input) else { return nil }
		let rate = dec.sampleRate, channelsIn = dec.channels
		// AAC for web players and TVs is stereo.
		let channelsOut = 2
		guard let enc = AudioToolboxCodec.aacEncoder(rate: rate, channels: channelsOut, bitrate: 192_000) else { return nil }
		decoder = dec
		encoder = enc
		self.channelsIn = channelsIn
		self.channelsOut = channelsOut
		self.rate = rate
		priming = Int64(enc.primingFrames)
		var t = MediaTrack(id: input.id, kind: .audio, codec: "aac")
		t.codecPrivate = enc.audioSpecificConfig
		t.channels = channelsOut
		t.sampleRate = Int(rate)
		t.timescale = 90_000
		t.language = input.language
		t.title = input.title
		t.isDefault = input.isDefault
		guard !t.codecPrivate.isEmpty else { return nil }
		output = t
	}

	/// Packets for what one packet of the source decodes to; may be none while the encoder fills up.
	func convert(_ p: Packet, scale: Int64) throws -> [Packet] {
		if started == nil { started = (p.pts * 90_000 + scale / 2) / scale }
		let samples = Self.mix(try decoder.decode(p.data), from: channelsIn, to: channelsOut)
		return packets(try encoder.encode(samples))
	}

	/// What the encoder still holds at the end of the stream.
	func finish() throws -> [Packet] { packets(try encoder.encode([], flush: true)) }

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
			for k in 0..<from {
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
