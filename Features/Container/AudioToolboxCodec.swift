import AudioToolbox
import Foundation

/// Turns packets of a compressed audio codec into interleaved Float32 samples.
nonisolated protocol AudioDecoder: AnyObject {
	var channels: Int { get }
	var sampleRate: Double { get }
	func decode(_ packet: [UInt8]) throws -> [Float]
}

/// Decodes and encodes audio with the system codecs of AudioToolbox.
nonisolated final class AudioToolboxCodec: AudioDecoder {
	enum Failure: Error { case status(OSStatus), unsupported }

	private let converter: AudioConverterRef
	private let feed = Feed()
	let inFormat: AudioStreamBasicDescription
	let outFormat: AudioStreamBasicDescription

	var channels: Int { Int(outFormat.mChannelsPerFrame) }
	var sampleRate: Double { outFormat.mSampleRate }

	private init(converter: AudioConverterRef, input: AudioStreamBasicDescription, output: AudioStreamBasicDescription) {
		self.converter = converter
		inFormat = input
		outFormat = output
	}

	deinit { AudioConverterDispose(converter) }

	// MARK: Formats

	/// Layouts the codecs of the system produce and accept, in the channel order they stand for.
	static func layoutTag(channels: Int) -> AudioChannelLayoutTag {
		switch channels {
		case 1: return kAudioChannelLayoutTag_Mono
		case 2: return kAudioChannelLayoutTag_Stereo
		case 3: return kAudioChannelLayoutTag_MPEG_3_0_A
		case 4: return kAudioChannelLayoutTag_Quadraphonic
		case 5: return kAudioChannelLayoutTag_MPEG_5_0_A
		case 6: return kAudioChannelLayoutTag_MPEG_5_1_A
		case 7: return kAudioChannelLayoutTag_MPEG_6_1_A
		default: return kAudioChannelLayoutTag_MPEG_7_1_C
		}
	}

	static func floatPCM(rate: Double, channels: Int) -> AudioStreamBasicDescription {
		AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
		                            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: UInt32(4 * channels),
		                            mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels), mChannelsPerFrame: UInt32(channels),
		                            mBitsPerChannel: 32, mReserved: 0)
	}

	private static func compressed(_ id: AudioFormatID, rate: Double, channels: Int, frames: UInt32, bits: UInt32 = 0) -> AudioStreamBasicDescription {
		AudioStreamBasicDescription(mSampleRate: rate, mFormatID: id, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: frames,
		                            mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: bits, mReserved: 0)
	}

	/// The system format and cookie for a codec of the file, nil when AudioToolbox does not decode it.
	private static func source(_ t: MediaTrack) -> (AudioStreamBasicDescription, [UInt8])? {
		let rate = Double(t.sampleRate ?? 48_000), ch = t.channels ?? 2
		switch t.codec {
		case "aac": return (compressed(kAudioFormatMPEG4AAC, rate: rate, channels: ch, frames: 1024), esds(t.codecPrivate))
		case "ac3": return (compressed(kAudioFormatAC3, rate: rate, channels: ch, frames: 1536), [])
		case "eac3": return (compressed(kAudioFormatEnhancedAC3, rate: rate, channels: ch, frames: 1536), [])
		case "mp3": return (compressed(kAudioFormatMPEGLayer3, rate: rate, channels: ch, frames: 1152), [])
		case "mp2": return (compressed(kAudioFormatMPEGLayer2, rate: rate, channels: ch, frames: 1152), [])
		case "mp1": return (compressed(kAudioFormatMPEGLayer1, rate: rate, channels: ch, frames: 384), [])
		case "flac": return (compressed(kAudioFormatFLAC, rate: rate, channels: ch, frames: 0, bits: 16), flacCookie(t))
		case "alac": return (alac(t, rate: rate, channels: ch), alacCookie(t))
		case "opus": return (compressed(kAudioFormatOpus, rate: 48_000, channels: ch, frames: 960), [])
		default: return nil
		}
	}

	/// Apple Lossless: the flag says how deep the source samples are, the cookie is the configuration in an "alac" atom.
	private static func alac(_ t: MediaTrack, rate: Double, channels: Int) -> AudioStreamBasicDescription {
		var d = compressed(kAudioFormatAppleLossless, rate: rate, channels: channels, frames: 4096)
		let depth = t.codecPrivate.count > 9 ? Int(t.codecPrivate[9]) : 16
		d.mFormatFlags = depth >= 32 ? 4 : depth >= 24 ? 3 : depth >= 20 ? 2 : 1
		return d
	}

	private static func alacCookie(_ t: MediaTrack) -> [UInt8] {
		let p = t.codecPrivate
		return p.count >= 28 ? [0, 0, 0, UInt8(8 + p.count)] + Array("alac".utf8) + p : p
	}

	/// The cookie for AAC is an ES descriptor with the AudioSpecificConfig inside.
	static func esds(_ asc: [UInt8]) -> [UInt8] {
		func desc(_ tag: Int, _ b: [UInt8]) -> [UInt8] { [UInt8(tag), 0x80, 0x80, 0x80, UInt8(b.count)] + b }
		let config = desc(4, [0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + desc(5, asc))
		return desc(3, [0, 0, 0] + config + desc(6, [2]))
	}

	/// Matroska keeps "fLaC" and the metadata blocks as the codec data; the converter wants the blocks.
	private static func flacCookie(_ t: MediaTrack) -> [UInt8] {
		let p = t.codecPrivate
		return p.starts(with: Array("fLaC".utf8)) ? Array(p.dropFirst(4)) : p
	}

	// MARK: Decoder

	/// The decoder of the app for a track: the system codecs, or its own where the system has none.
	static func anyDecoder(for track: MediaTrack) -> AudioDecoder? {
		if track.codec == "vorbis" { return try? VorbisDecoder(codecPrivate: track.codecPrivate) }
		if track.codec == "flac" { return try? FlacDecoder(codecPrivate: track.codecPrivate) }
		if track.codec == "dts" { return DTSDecoder(track: track) }
		if track.codec.hasPrefix("pcm_") { return PCMDecoder(track: track) }
		return decoder(for: track)
	}

	static func decoder(for track: MediaTrack) -> AudioToolboxCodec? {
		guard let (input, cookie) = source(track) else { return nil }
		var inFormat = input
		var outFormat = floatPCM(rate: input.mSampleRate, channels: Int(input.mChannelsPerFrame))
		var converter: AudioConverterRef?
		guard AudioConverterNew(&inFormat, &outFormat, &converter) == noErr, let converter else { return nil }
		if !cookie.isEmpty, AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, UInt32(cookie.count), cookie) != noErr {
			AudioConverterDispose(converter)
			return nil
		}
		let codec = AudioToolboxCodec(converter: converter, input: inFormat, output: outFormat)
		codec.setOutputLayout(channels: Int(input.mChannelsPerFrame))
		return codec
	}

	private func setOutputLayout(channels: Int) {
		var layout = AudioChannelLayout()
		layout.mChannelLayoutTag = Self.layoutTag(channels: channels)
		_ = AudioConverterSetProperty(converter, kAudioConverterOutputChannelLayout, UInt32(MemoryLayout<AudioChannelLayout>.size), &layout)
	}

	/// Interleaved Float32 samples of one compressed packet, possibly none while the decoder fills up.
	func decode(_ packet: [UInt8]) throws -> [Float] {
		guard !packet.isEmpty else { return [] }
		feed.set(packet)
		let channels = Int(outFormat.mChannelsPerFrame)
		// Room for the largest packet of any codec (Opus: 120 ms), kept between calls.
		let room = max(Int(inFormat.mFramesPerPacket) * 2, 6000)
		if scratch.count < room * channels { scratch = [Float](repeating: 0, count: room * channels) }
		var out = scratch
		scratch = []
		defer { scratch = out }
		var count = UInt32(room)
		let status: OSStatus = out.withUnsafeMutableBytes { raw in
			var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
			return AudioConverterFillComplexBuffer(converter, feedCallback, Unmanaged.passUnretained(feed).toOpaque(), &count, &list, nil)
		}
		guard status == noErr || status == noMoreInput else { throw Failure.status(status) }
		return Array(out[0..<Int(count) * channels])
	}

	// MARK: Encoder

	/// An AAC-LC encoder for Float32 input of the given layout.
	static func aacEncoder(rate: Double, channels: Int, bitrate: Int) -> AudioToolboxCodec? {
		var input = floatPCM(rate: rate, channels: channels)
		var output = compressed(kAudioFormatMPEG4AAC, rate: rate, channels: channels, frames: 1024)
		output.mFormatFlags = 2 // MPEG-4 audio object type AAC-LC
		var converter: AudioConverterRef?
		guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
		var rateValue = UInt32(bitrate)
		_ = AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, 4, &rateValue)
		let codec = AudioToolboxCodec(converter: converter, input: input, output: output)
		codec.setInputLayout(channels: channels)
		return codec
	}

	private func setInputLayout(channels: Int) {
		var layout = AudioChannelLayout()
		layout.mChannelLayoutTag = Self.layoutTag(channels: channels)
		_ = AudioConverterSetProperty(converter, kAudioConverterInputChannelLayout, UInt32(MemoryLayout<AudioChannelLayout>.size), &layout)
		_ = AudioConverterSetProperty(converter, kAudioConverterOutputChannelLayout, UInt32(MemoryLayout<AudioChannelLayout>.size), &layout)
	}

	/// Frames of silence an encoder puts in front of the sound.
	var primingFrames: Int {
		var info = AudioConverterPrimeInfo()
		var size = UInt32(MemoryLayout<AudioConverterPrimeInfo>.size)
		guard AudioConverterGetProperty(converter, kAudioConverterPrimeInfo, &size, &info) == noErr else { return 0 }
		return Int(info.leadingFrames)
	}

	/// The AudioSpecificConfig of an encoder, from its cookie.
	var audioSpecificConfig: [UInt8] {
		var size: UInt32 = 0
		guard AudioConverterGetPropertyInfo(converter, kAudioConverterCompressionMagicCookie, &size, nil) == noErr, size > 0 else { return [] }
		var cookie = [UInt8](repeating: 0, count: Int(size))
		guard AudioConverterGetProperty(converter, kAudioConverterCompressionMagicCookie, &size, &cookie) == noErr else { return [] }
		return Self.specificInfo(of: Array(cookie[0..<Int(size)]))
	}

	/// The decoder specific info inside an ES descriptor.
	private static func specificInfo(of d: [UInt8]) -> [UInt8] {
		var c = Cursor(d)
		func length(_ c: inout Cursor) -> Int? {
			var n = 0
			for _ in 0..<4 {
				guard let x = try? c.u8() else { return nil }
				n = n << 7 | x & 0x7F
				if x & 0x80 == 0 { return n }
			}
			return nil
		}
		while !c.atEnd, let tag = try? c.u8(), let n = length(&c) {
			switch tag {
			case 3: _ = try? c.skip(3)
			case 4: _ = try? c.skip(13)
			case 5: return (try? c.take(min(n, c.remaining))) ?? []
			default: _ = try? c.skip(min(n, c.remaining))
			}
		}
		return []
	}

	/// Packets for Float32 samples; with `flush` the rest is padded with silence and encoded too.
	func encode(_ samples: [Float], flush: Bool = false) throws -> [[UInt8]] {
		pcm += samples
		let channels = Int(inFormat.mChannelsPerFrame)
		let frames = Int(outFormat.mFramesPerPacket)
		if flush, !pcm.isEmpty { pcm += [Float](repeating: 0, count: (frames * channels - pcm.count % (frames * channels)) % (frames * channels)) }
		var out: [[UInt8]] = []
		while pcm.count >= frames * channels {
			feed.setPCM(Array(pcm[0..<frames * channels]), channels: channels)
			pcm.removeFirst(frames * channels)
			var packets: UInt32 = 1
			var buffer = [UInt8](repeating: 0, count: 8192)
			var description = AudioStreamPacketDescription()
			let status: OSStatus = buffer.withUnsafeMutableBytes { raw in
				var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
				return AudioConverterFillComplexBuffer(converter, feedCallback, Unmanaged.passUnretained(feed).toOpaque(), &packets, &list, &description)
			}
			guard status == noErr || status == noMoreInput else { throw Failure.status(status) }
			if packets > 0 { out.append(Array(buffer[Int(description.mStartOffset)..<Int(description.mStartOffset) + Int(description.mDataByteSize)])) }
		}
		return out
	}

	private var pcm: [Float] = []
	private var scratch: [Float] = []
}

private nonisolated let noMoreInput: OSStatus = 1_852_797_029 // 'nmin'

/// The data the converter asks for next, held in memory that stays valid until the call returns.
private nonisolated final class Feed {
	private var capacity = 0
	private var buffer: UnsafeMutableRawPointer?
	private var size = 0
	private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
	private var packets: UInt32 = 0
	private var channels: UInt32 = 0
	private var done = true

	deinit {
		buffer?.deallocate()
		description.deallocate()
	}

	private func store(_ pointer: UnsafeRawBufferPointer) {
		if pointer.count > capacity {
			buffer?.deallocate()
			buffer = UnsafeMutableRawPointer.allocate(byteCount: max(pointer.count, 1), alignment: 16)
			capacity = pointer.count
		}
		if let base = pointer.baseAddress { buffer?.copyMemory(from: base, byteCount: pointer.count) }
		size = pointer.count
		done = false
	}

	/// One compressed packet.
	func set(_ bytes: [UInt8]) {
		bytes.withUnsafeBytes { store($0) }
		description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(bytes.count))
		packets = 1
		channels = 0
	}

	/// A block of interleaved samples; the converter counts their frames.
	func setPCM(_ samples: [Float], channels: Int) {
		samples.withUnsafeBytes { store($0) }
		packets = UInt32(samples.count / channels)
		self.channels = UInt32(channels)
	}

	func deliver(_ count: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutablePointer<AudioBufferList>,
	             _ descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
		guard !done else {
			count.pointee = 0
			return noMoreInput
		}
		done = true
		count.pointee = packets
		data.pointee.mNumberBuffers = 1
		data.pointee.mBuffers.mNumberChannels = channels
		data.pointee.mBuffers.mDataByteSize = UInt32(size)
		data.pointee.mBuffers.mData = buffer
		if let descriptions, channels == 0 { descriptions.pointee = description }
		return noErr
	}
}

private nonisolated func feedCallback(
	_: AudioConverterRef, _ count: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutablePointer<AudioBufferList>,
	_ descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?, _ user: UnsafeMutableRawPointer?
) -> OSStatus {
	guard let user else { return -1 }
	return Unmanaged<Feed>.fromOpaque(user).takeUnretainedValue().deliver(count, data, descriptions)
}
