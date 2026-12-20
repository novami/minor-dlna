import Foundation

/// Codec names (ffprobe spelling) from the identifiers containers use.
nonisolated enum CodecNames {
	static func matroska(_ id: String, private p: [UInt8], bitDepth: Int?) -> (kind: TrackKind, name: String) {
		if id.hasPrefix("V_MPEG4/ISO/AVC") { return (.video, "h264") }
		if id.hasPrefix("V_MPEGH/ISO/HEVC") { return (.video, "hevc") }
		if id.hasPrefix("V_MPEG4/ISO/") || id.hasPrefix("V_MPEG4/MS/V2") { return (.video, id.hasSuffix("V2") ? "msmpeg4v2" : "mpeg4") }
		if id == "V_MPEG4/MS/V3" { return (.video, "msmpeg4v3") }
		if id.hasPrefix("V_MS/VFW/FOURCC"), p.count >= 20 { return (.video, videoFourCC(Array(p[16..<20]))) }
		if id.hasPrefix("A_MS/ACM"), p.count >= 2 { return (.audio, waveFormat(Int(p[0]) | Int(p[1]) << 8, p, bitDepth)) }
		if id.hasPrefix("A_AAC") { return (.audio, "aac") }
		if id.hasPrefix("A_DTS") { return (.audio, "dts") }
		if id.hasPrefix("A_PCM/INT/LIT") { return (.audio, bitDepth == 8 ? "pcm_u8" : "pcm_s\(bitDepth ?? 16)le") }
		if id.hasPrefix("A_PCM/INT/BIG") { return (.audio, "pcm_s\(bitDepth ?? 16)be") }
		if id.hasPrefix("A_PCM/FLOAT") { return (.audio, bitDepth == 64 ? "pcm_f64le" : "pcm_f32le") }
		if id.hasPrefix("S_TEXT/ASS") || id.hasPrefix("S_ASS") { return (.subtitle, "ass") }
		if id.hasPrefix("S_TEXT/SSA") || id.hasPrefix("S_SSA") { return (.subtitle, "ssa") }
		return table[id] ?? (id.hasPrefix("V_") ? (.video, id) : id.hasPrefix("A_") ? (.audio, id) : id.hasPrefix("S_") ? (.subtitle, id) : (.other, id))
	}

	private static let table: [String: (TrackKind, String)] = [
		"V_MPEG2": (.video, "mpeg2video"), "V_MPEG1": (.video, "mpeg1video"), "V_VP8": (.video, "vp8"), "V_VP9": (.video, "vp9"),
		"V_AV1": (.video, "av1"), "V_THEORA": (.video, "theora"), "V_PRORES": (.video, "prores"), "V_UNCOMPRESSED": (.video, "rawvideo"),
		"V_REAL/RV10": (.video, "rv10"), "V_REAL/RV20": (.video, "rv20"), "V_REAL/RV30": (.video, "rv30"), "V_REAL/RV40": (.video, "rv40"),
		"A_AC3": (.audio, "ac3"), "A_EAC3": (.audio, "eac3"), "A_TRUEHD": (.audio, "truehd"), "A_MLP": (.audio, "mlp"),
		"A_MPEG/L3": (.audio, "mp3"), "A_MPEG/L2": (.audio, "mp2"), "A_MPEG/L1": (.audio, "mp1"), "A_FLAC": (.audio, "flac"),
		"A_VORBIS": (.audio, "vorbis"), "A_OPUS": (.audio, "opus"), "A_ALAC": (.audio, "alac"), "A_WAVPACK4": (.audio, "wavpack"),
		"A_TTA1": (.audio, "tta"), "A_REAL/COOK": (.audio, "cook"), "A_REAL/28_8": (.audio, "ra_288"), "A_REAL/14_4": (.audio, "ra_144"),
		"S_TEXT/UTF8": (.subtitle, "subrip"), "S_TEXT/WEBVTT": (.subtitle, "webvtt"), "S_HDMV/PGS": (.subtitle, "hdmv_pgs_subtitle"),
		"S_VOBSUB": (.subtitle, "dvd_subtitle"), "S_DVBSUB": (.subtitle, "dvb_subtitle"), "S_HDMV/TEXTST": (.subtitle, "hdmv_text_subtitle"),
	]

	/// BITMAPINFOHEADER compression codes.
	static func videoFourCC(_ code: [UInt8]) -> String {
		switch String(decoding: code, as: UTF8.self).uppercased() {
		case "XVID", "DIVX", "DX50", "FMP4", "MP4V", "DIV5", "DIV6", "3IV2": return "mpeg4"
		case "DIV3", "DIV4", "MP43", "COL1": return "msmpeg4v3"
		case "MP42", "DIV2": return "msmpeg4v2"
		case "MPG4", "DIV1", "MP41": return "msmpeg4v1"
		case "WMV1": return "wmv1"
		case "WMV2": return "wmv2"
		case "WMV3": return "wmv3"
		case "WVC1", "WMVA": return "vc1"
		case "H264", "X264", "AVC1", "DAVC": return "h264"
		case "HEVC", "HVC1", "H265": return "hevc"
		case "MJPG", "AVRN": return "mjpeg"
		case "MPG2", "MPEG": return "mpeg2video"
		case "VP80": return "vp8"
		case "VP90": return "vp9"
		default: return String(decoding: code, as: UTF8.self).lowercased().trimmingCharacters(in: .whitespaces)
		}
	}

	/// WAVEFORMATEX format tags.
	static func waveFormat(_ tag: Int, _ header: [UInt8], _ bitDepth: Int?) -> String {
		switch tag {
		case 0x0001: return bitDepth == 8 ? "pcm_u8" : "pcm_s\(bitDepth ?? 16)le"
		case 0x0003: return bitDepth == 64 ? "pcm_f64le" : "pcm_f32le"
		case 0x0002: return "adpcm_ms"
		case 0x0011: return "adpcm_ima_wav"
		case 0x0050: return "mp2"
		case 0x0055: return "mp3"
		case 0x00FF, 0x1600, 0x1602: return "aac"
		case 0x0160: return "wmav1"
		case 0x0161: return "wmav2"
		case 0x0162: return "wmapro"
		case 0x0163: return "wmalossless"
		case 0x2000: return "ac3"
		case 0x2001: return "dts"
		case 0xFFFE where header.count >= 26: return waveFormat(Int(header[24]) | Int(header[25]) << 8, [], bitDepth)
		default: return String(format: "0x%04x", tag)
		}
	}
}
