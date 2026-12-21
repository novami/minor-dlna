import Foundation

/// One compressed frame (or audio frame) with its times, in ticks of its track's timescale.
nonisolated struct Packet: Sendable {
	/// Index into MediaFile.tracks.
	var track: Int
	var data: [UInt8]
	var pts: Int64
	/// Decode time; nil when the container stores only presentation times.
	var dts: Int64?
	var duration: Int64 = 0
	var keyframe: Bool
}

/// Reads the packets of a file in file order.
nonisolated protocol PacketSource: AnyObject, Sendable {
	var file: MediaFile { get }
	/// Moves to the keyframe of the first video track at or before the time (the time itself without video) and
	/// returns where the next packets start, in seconds. Audio before that point is dropped.
	func seek(to seconds: Double) throws -> Double
	/// nil at the end of the file.
	func next() throws -> Packet?
}

nonisolated extension MediaFile {
	var firstVideo: Int? { tracks.firstIndex { $0.kind == .video && !$0.attachedPicture } }
	var firstAudio: Int? { tracks.firstIndex { $0.kind == .audio } }
}
