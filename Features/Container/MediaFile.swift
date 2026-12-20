import Foundation

nonisolated enum TrackKind: Sendable, Equatable {
	case video, audio, subtitle, other
}

/// One stream of a container. Codec names are the ffprobe names ("h264", "hevc", "ac3", "subrip"), which the
/// library database and the client profiles already use.
nonisolated struct MediaTrack: Sendable, Equatable {
	var id = 0
	var kind = TrackKind.other
	var codec = ""
	var codecPrivate: [UInt8] = []
	var width: Int?
	var height: Int?
	var pixFmt: String?
	var channels: Int?
	var sampleRate: Int?
	var language: String?
	var title: String?
	var isDefault = false
	var isForced = false
	var attachedPicture = false
	/// Ticks per second of the packet timestamps of this track.
	var timescale = 1000
	/// Nominal length of one frame in nanoseconds.
	var defaultDuration: Int64?
	/// Bytes the container removed from the start of every packet (Matroska header stripping).
	var strippedHeader: [UInt8] = []
	/// Bytes per block of constant-size audio (AVI): a chunk holds as many blocks as it has times this size.
	var sampleSize = 0
	/// The packets already have the form MPEG-TS carries: Annex B video, AAC with ADTS headers.
	var inTransportForm = false
	/// Colour description of the video (ITU-T H.273 numbers) when the container states one.
	var colour: Colour?
	/// Dolby Vision profile of the video, 0 without it.
	var dolbyVisionProfile = 0

	struct Colour: Sendable, Equatable {
		var primaries = 2
		var transfer = 2
		var matrix = 2
		var fullRange = false
	}
}

/// What a container says about itself, without reading any media data.
nonisolated struct MediaFile: Sendable, Equatable {
	/// ffprobe's format name; the first component is what client profiles compare.
	var container = ""
	var durationMs: Int?
	var bitrate: Int?
	var tracks: [MediaTrack] = []
	/// Lowercased keys.
	var tags: [String: String] = [:]

	var probeInfo: ProbeInfo {
		var info = ProbeInfo()
		info.durationMs = durationMs
		info.bitrate = bitrate
		info.container = container
		info.tags = tags
		for t in tracks {
			switch t.kind {
			case .video where t.attachedPicture:
				info.hasPicture = true
			case .video where info.videoCodec == nil:
				(info.videoCodec, info.width, info.height, info.pixFmt) = (t.codec, t.width, t.height, t.pixFmt)
			case .audio where info.audioCodec == nil:
				(info.audioCodec, info.channels) = (t.codec, t.channels)
			default:
				break
			}
		}
		return info
	}

	/// Average rate of the whole file, as ffprobe computes it.
	static func bitrate(size: Int64, durationMs: Int?) -> Int? {
		guard let d = durationMs, d > 0 else { return nil }
		return Int(size * 8000 / Int64(d))
	}
}
