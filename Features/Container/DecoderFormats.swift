import CoreMedia
import Foundation
import VideoToolbox

/// Sample descriptions for the video VideoToolbox decodes, from what a container states about the track.
nonisolated enum DecoderFormats {
	private static let supplemental: Void = {
		// VP9 and AV1 decoders ship with the system but only register themselves on request.
		VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
		VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1)
	}()

	static func codecType(_ codec: String) -> CMVideoCodecType? {
		_ = supplemental
		return [
			"h264": kCMVideoCodecType_H264, "hevc": kCMVideoCodecType_HEVC, "mpeg2video": kCMVideoCodecType_MPEG2Video, "mpeg1video": kCMVideoCodecType_MPEG1Video,
			"h263": kCMVideoCodecType_H263, "mjpeg": kCMVideoCodecType_JPEG, "prores": kCMVideoCodecType_AppleProRes422,
			"mpeg4": kCMVideoCodecType_MPEG4Video, "vp9": kCMVideoCodecType_VP9, "av1": kCMVideoCodecType_AV1,
		][codec]
	}

	/// Whether the system decodes the codec on this Mac (AV1 only with a hardware decoder).
	static func decodes(_ codec: String) -> Bool {
		guard let type = codecType(codec) else { return false }
		return codec == "av1" ? VTIsHardwareDecodeSupported(type) : true
	}

	/// The description is built from the first packet (MPEG-4 and VP9 keep their setup in the stream).
	static func needsSample(_ t: MediaTrack) -> Bool {
		(t.codec == "mpeg4" || t.codec == "vp9") && t.codecPrivate.isEmpty
	}

	static func description(_ t: MediaTrack, sample: [UInt8]? = nil) -> CMVideoFormatDescription? {
		guard let type = codecType(t.codec), let w = t.width, let h = t.height else { return nil }
		var atoms: [String: Data] = [:]
		switch t.codec {
		case "h264", "hevc":
			guard !t.codecPrivate.isEmpty else { return nil }
			atoms[t.codec == "h264" ? "avcC" : "hvcC"] = Data(t.codecPrivate)
		case "mpeg4":
			let config = t.codecPrivate.isEmpty ? sample.flatMap(visualObjectHeaders) : t.codecPrivate
			guard let config else { return nil }
			atoms["esds"] = Data(esds(config))
		case "vp9":
			guard let config = t.codecPrivate.isEmpty ? sample.flatMap(vpcC) : t.codecPrivate else { return nil }
			atoms["vpcC"] = Data(config)
		case "av1":
			guard !t.codecPrivate.isEmpty else { return nil }
			atoms["av1C"] = Data(t.codecPrivate)
		default: break
		}
		var extensions: CFDictionary?
		if !atoms.isEmpty { extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms as CFDictionary] as CFDictionary }
		var fd: CMVideoFormatDescription?
		guard CMVideoFormatDescriptionCreate(allocator: nil, codecType: type, width: Int32(w), height: Int32(h), extensions: extensions, formatDescriptionOut: &fd) == noErr else { return nil }
		return fd
	}

	// MARK: MPEG-4 Visual

	/// Everything before the first picture (start code 000001B6): the sequence, object and layer headers.
	private static func visualObjectHeaders(_ b: [UInt8]) -> [UInt8]? {
		var i = 0
		var start: Int?
		while i + 3 < b.count {
			if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
				if b[i + 3] == 0xB6 { return start.map { Array(b[$0..<i]) } }
				if start == nil, b[i + 3] == 0xB0 || b[i + 3] < 0x30 { start = i }
				i += 3
			} else {
				i += 1
			}
		}
		return nil
	}

	/// The payload of an esds box for MPEG-4 Visual with the given decoder setup.
	private static func esds(_ config: [UInt8]) -> [UInt8] {
		func desc(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] { [tag, 0x80, 0x80, 0x80, UInt8(body.count)] + body }
		let decoderConfig = desc(4, [0x20, 0x11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + desc(5, config))
		return [0, 0, 0, 0] + desc(3, [0, 1, 0] + decoderConfig + desc(6, [2]))
	}

	// MARK: VP9

	/// A vpcC record from the uncompressed header of a key frame.
	private static func vpcC(_ b: [UInt8]) -> [UInt8]? {
		var r = BitReader(raw: b)
		guard r.bits(2) == 2 else { return nil }
		let low = r.bits(1), high = r.bits(1)
		let profile = high << 1 | low
		if profile == 3 { _ = r.bits(1) }
		if r.bits(1) == 1 { return nil } // show_existing_frame
		guard r.bits(1) == 0 else { return nil } // not a key frame
		_ = r.bits(2)
		guard r.bits(24) == 0x498342 else { return nil }
		var depth = 8
		if profile >= 2 { depth = r.bits(1) == 1 ? 12 : 10 }
		let colourSpace = r.bits(3)
		var chroma = 1 // 4:2:0 vertical
		var fullRange = 0
		if colourSpace != 7 {
			fullRange = r.bits(1)
			if profile == 1 || profile == 3 {
				let sx = r.bits(1), sy = r.bits(1)
				chroma = sx == 1 && sy == 1 ? 1 : sx == 1 ? 2 : 3
				_ = r.bits(1)
			}
		} else if profile == 1 || profile == 3 {
			chroma = 3
			fullRange = 1
		}
		return [1, 0, 0, 0, UInt8(profile), 10, UInt8(depth << 4 | chroma << 1 | fullRange), 2, 2, 2, 0, 0]
	}
}
