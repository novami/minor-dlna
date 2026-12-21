import Foundation

/// One entry of the ContentDirectory tree.
nonisolated struct CatalogObject: Sendable, Equatable {
	var id: String
	var parentID: String
	var title: String
	var isContainer: Bool
	var childCount: Int?
	var upnpClass: String?
	var path: String?
	/// The path as indexed, the key of play state; `media(_:)` resolves `path` but never this.
	var indexPath: String?
	var format: MediaFormat?
	var size: Int64 = 0
	var modified: Date?
	var year: Int?
	var taken: Date?
	var durationMs: Int?
	var width: Int?
	var height: Int?
	var artist: String?
	var album: String?
	var genre: String?
	var track: Int?
	var subtitle: String?
	var orientation: Int?
	// From the container readers, for the transcoding decision.
	var container: String?
	var videoCodec: String?
	var audioCodec: String?
	var pixFmt: String?
	var channels: Int?
	/// Item whose thumbnail is the album art (/thumb/<id>/tn.jpg).
	var artItem: Int64?
	/// Matched movie or show whose poster is the album art (/poster/<id>/tn.jpg); wins over artItem.
	var poster: Int64?
	var overview: String?
	var director: String?
	var cast: [String] = []
	/// Saved playback position, 0 = from the start.
	var positionMs = 0
	var watched = false
}
