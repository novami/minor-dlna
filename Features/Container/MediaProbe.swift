import Foundation

/// Reads what a media file says about itself with the app's own container readers.
nonisolated enum MediaProbe {
	/// Throws ContainerError.unsupported for a format none of the readers knows.
	static func probe(path: String) throws -> MediaFile {
		let src = try ByteSource(path: path)
		let head = try src.read(0, 4096)
		if Matroska.sniff(head) { return try Matroska.probe(src) }
		if MP4.sniff(head) { return try MP4.probe(src) }
		if AudioFiles.sniffFLAC(head) { return try AudioFiles.probeFLAC(src) }
		if AudioFiles.sniffOgg(head) { return try AudioFiles.probeOgg(src) }
		if AudioFiles.sniffWAV(head) { return try AudioFiles.probeWAV(src) }
		if LegacyContainers.sniffAVI(head) { return try LegacyContainers.probeAVI(src) }
		if LegacyContainers.sniffASF(head) { return try LegacyContainers.probeASF(src) }
		if MPEGTS.sniff(head) { return try MPEGTS.probe(src) }
		if LegacyContainers.sniffPS(head) { return try LegacyContainers.probePS(src) }
		if AudioFiles.sniffMP3(head) { return try AudioFiles.probeMP3(src) }
		if AudioFiles.sniffADTS(head) { return try AudioFiles.probeADTS(src) }
		// A FLAC file behind an ID3v2 tag.
		if let tag = try ID3.read(src), tag.length > 0 {
			let after = try src.read(Int64(tag.length), 4)
			if AudioFiles.sniffFLAC(after) { return try AudioFiles.probeFLAC(src, at: Int64(tag.length)) }
		}
		throw ContainerError.unsupported
	}

	/// A packet reader for the file, ContainerError.unsupported when no reader handles its format yet.
	static func reader(path: String) throws -> PacketSource {
		let head = try ByteSource(path: path).read(0, 4096)
		if Matroska.sniff(head) { return try MatroskaReader(path: path) }
		if MP4.sniff(head) { return try MP4Reader.open(path: path) }
		if LegacyContainers.sniffAVI(head) { return try AVIReader.open(path: path) }
		if AudioFiles.sniffOgg(head) { return try OggReader(path: path) }
		if MPEGTS.sniff(head) { return try TSReader(path: path) }
		if LegacyContainers.sniffPS(head) { return try PSReader(path: path) }
		// Plain audio files.
		let f = try probe(path: path)
		if AudioFiles.sniffFLAC(head) || f.container == "flac" { return try AudioFileReader(path: path, kind: .flac, file: f) }
		if AudioFiles.sniffWAV(head) { return try AudioFileReader(path: path, kind: .wav, file: f) }
		if f.container == "mp3" { return try AudioFileReader(path: path, kind: .mp3, file: f) }
		if f.container == "aac" { return try AudioFileReader(path: path, kind: .adts, file: f) }
		throw ContainerError.unsupported
	}
}
