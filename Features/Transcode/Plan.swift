import Foundation

/// How a file reaches the client; both nil is direct play. The plan is part of the stream URL,
/// so the streaming request does not depend on which player component fetches it.
nonisolated struct Plan: Sendable, Equatable {
	/// sdr: HDR tone-mapped to 1080p H.264, only for web players.
	enum Video: String, Sendable { case copy, h264, sdr }
	enum Audio: String, Sendable { case copy, aac, ac3, flac }

	var video: Video?
	var audio: Audio?

	static let direct = Plan()
	var isDirect: Bool { self == .direct }

	/// "copy-ac3", "x-flac"
	var key: String { (video?.rawValue ?? "x") + "-" + (audio?.rawValue ?? "x") }

	/// Accepts only known values.
	init?(key: some StringProtocol) {
		let p = key.split(separator: "-", omittingEmptySubsequences: false)
		guard p.count == 2 else { return nil }
		let v = p[0] == "x" ? nil : Video(rawValue: String(p[0])), a = p[1] == "x" ? nil : Audio(rawValue: String(p[1]))
		guard v != nil || p[0] == "x", a != nil || p[1] == "x", v != nil || a != nil else { return nil }
		video = v
		audio = a
	}

	init(video: Video? = nil, audio: Audio? = nil) {
		self.video = video
		self.audio = audio
	}

	var mime: String { video == nil ? "audio/flac" : "video/mpeg" }
	var ext: String { video == nil ? "flac" : "ts" }

	/// Time-based seeking only: the output size is unknown, so byte ranges are not offered.
	static let contentFeatures = "DLNA.ORG_OP=10;DLNA.ORG_CI=1;DLNA.ORG_FLAGS=01700000000000000000000000000000"
	var protocolInfo: String { "http-get:*:\(mime):\(Self.contentFeatures)" }

	/// /transcode/<item>/<key>.<ext>
	func path(item: Int64) -> String { "/transcode/\(item)/\(key).\(ext)" }

	/// MPEG-TS can carry these when copying.
	private static let tsAudio: Set<String> = ["aac", "ac3", "eac3", "mp3", "mp2", "dts"]

	/// What the app itself can decode: the system codecs for video and audio, and its own decoders for Vorbis and FLAC.
	private static let decodableAudio: Set<String> = ["aac", "ac3", "eac3", "mp3", "mp2", "mp1", "flac", "alac", "opus", "vorbis", "dts"]
	/// Video that fits MPEG-TS and fragmented MP4 as it is.
	private static let copyableVideo: Set<String> = ["h264", "hevc", "mpeg2video", "mpeg1video"]
	private static let copyableAudio: Set<String> = ["aac", "ac3", "eac3", "dts", "mp3", "mp2", "mp1"]

	/// Containers the app reads packets from.
	private static let readableContainers: Set<String> = ["matroska", "mov", "avi", "ogg", "mpegts", "mpeg", "flac", "wav", "mp3", "aac"]

	/// The plan, or direct play when the app cannot make it (a codec it does not decode): the player tries the original.
	private static func feasible(_ plan: Plan, _ o: CatalogObject) -> Plan {
		if plan.isDirect { return plan }
		guard let first = o.container?.split(separator: ",").first, readableContainers.contains(String(first)) else { return .direct }
		let vc = o.videoCodec ?? "", ac = o.audioCodec ?? ""
		var decodes = ac.hasPrefix("pcm_") || decodableAudio.contains(ac)
		if ac == "dts", let path = o.path { decodes = DTSDecoder.decodes(path: path) }
		if vc == "mpeg4", plan.video != nil, plan.video != .copy, let path = o.path, !MPEG4VideoDecoder.supports(path: path) { return .direct }
		switch plan.video {
		case .copy where !copyableVideo.contains(vc): return .direct
		case .h264 where !DecoderFormats.decodes(vc), .sdr where !DecoderFormats.decodes(vc): return .direct
		default: break
		}
		switch plan.audio {
		case .copy where !copyableAudio.contains(ac): return .direct
		case .aac where !decodes, .ac3 where !decodes, .flac where !decodes: return .direct
		default: break
		}
		return plan
	}

	/// Direct play when the profile allows it, otherwise the cheapest conversion.
	static func decide(_ p: Profile, _ o: CatalogObject) -> Plan { feasible(plan(p, o), o) }

	private static func plan(_ p: Profile, _ o: CatalogObject) -> Plan {
		guard let kind = o.format?.kind, kind != .image else { return .direct }
		let container = o.container?.split(separator: ",").first.map(String.init) ?? ""
		// Unknown details (not probed yet or it failed): try direct play rather than guessing.
		if container.isEmpty || (kind == .video && (o.videoCodec ?? "").isEmpty) { return .direct }
		let containerOK = p.containers?.contains(container) ?? true
		let audioOK = o.audioCodec.map { p.audioCodecs?.contains($0) ?? true } ?? true

		if kind == .audio { return containerOK && audioOK ? .direct : Plan(audio: .flac) }

		let vc = o.videoCodec ?? ""
		var videoOK = p.videoCodecs?.contains(vc) ?? true
		if vc == "h264", is10Bit(o.pixFmt), !p.video10BitH264, p.videoCodecs != nil { videoOK = false }
		if containerOK, videoOK, audioOK { return .direct }

		var plan = Plan(video: .copy, audio: .copy)
		// MPEG-TS cannot carry VP9/AV1, so those are re-encoded when remuxing is needed.
		if !videoOK || vc == "vp9" || vc == "av1" { plan.video = .h264 }
		if let ac = o.audioCodec {
			if !audioOK || !tsAudio.contains(ac) { plan.audio = (o.channels ?? 0) > 2 ? .ac3 : .aac } // ac3 keeps 5.1
		} else {
			plan.audio = nil
		}
		return plan
	}

	/// Direct play of what every current browser plays from an MP4/MP3/FLAC file, otherwise fragmented MP4
	/// with H.264 (HEVC when the browser decodes it) and AAC.
	static func decideBrowser(_ o: CatalogObject, hevc: Bool) -> Plan { feasible(browserPlan(o, hevc: hevc), o) }

	private static func browserPlan(_ o: CatalogObject, hevc: Bool) -> Plan {
		guard let kind = o.format?.kind, kind == .video || kind == .audio,
		      let container = o.container?.split(separator: ",").first.map(String.init), !container.isEmpty else { return .direct }
		if kind == .audio {
			return browserAudioFiles.contains(container) && browserAudio.contains(o.audioCodec ?? "") ? .direct : Plan(audio: .aac)
		}
		let vc = o.videoCodec ?? ""
		let videoOK = (vc == "h264" && !is10Bit(o.pixFmt)) || (vc == "hevc" && hevc)
		let audioOK = o.audioCodec.map { ["aac", "mp3"].contains($0) } ?? true
		if container == "mov", videoOK, audioOK { return .direct }
		return Plan(video: videoOK ? .copy : .h264, audio: o.audioCodec == nil ? nil : audioOK ? .copy : .aac)
	}

	private static let browserAudioFiles: Set = ["mp3", "mov", "flac", "wav", "aac"]
	private static let browserAudio: Set = ["mp3", "aac", "flac", "pcm_s16le", "pcm_s24le"]

	static func is10Bit(_ pixFmt: String?) -> Bool {
		guard let f = pixFmt else { return false }
		return f.contains("10") || f.contains("12")
	}
}
