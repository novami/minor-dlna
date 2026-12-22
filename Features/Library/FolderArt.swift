import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A picture for a folder's collage: the poster of a matched title, or the thumbnail of an item when there is none.
nonisolated struct FolderPicture: Sendable, Equatable {
	var poster: Int64?
	var item: Int64
}

nonisolated extension LibraryCatalog {
	/// Pictures of what is in a container at any depth, posters first, each title or album once. More than a collage needs,
	/// as some may turn out to have no picture.
	func pictures(_ id: String) throws -> [FolderPicture] {
		guard let scope = try artScope(id) else { return [] }
		// Inside a show every episode counts, elsewhere the show does.
		let show = id.first == "S" ? "" : "WHEN i.show_id IS NOT NULL THEN 's' || i.show_id"
		let found = try db.query("""
			SELECT CASE WHEN m.poster THEN m.id WHEN ms.poster THEN ms.id END AS poster_id, MIN(i.id),
			CASE WHEN m.poster THEN 'm' || m.id WHEN ms.poster THEN 'm' || ms.id
			WHEN i.album_id IS NOT NULL THEN 'a' || i.album_id \(show) ELSE i.id END AS title_key
			FROM item i LEFT JOIN show s ON s.id = i.show_id \(Self.movieMeta) \(Self.showMeta)
			WHERE (i.category != 'music' OR i.has_art) AND \(scope.filter)
			GROUP BY title_key ORDER BY poster_id IS NULL, \(scope.order) LIMIT ?
			""", scope.args + [scope.skip + 12]) { FolderPicture(poster: $0.optInt(0).map(Int64.init), item: $0.int64(1)) }
		let posters = found.filter { $0.poster != nil }
		let pool = posters.count >= FolderArt.cells ? posters : found
		return pool.count >= scope.skip + FolderArt.cells ? Array(pool.dropFirst(scope.skip)) : pool
	}

	private struct ArtScope {
		var filter: String
		var args: [any SQLBindable]
		var order = "COALESCE(m.sort_title, ms.sort_title, i.sort_title)"
		/// Views of one category hold the same titles, so each starts further on to look different.
		var skip = 0
	}

	private func artScope(_ id: String) throws -> ArtScope? {
		switch id.first {
		case "C":
			let (c, v) = try parseCategory(id)
			var scope = ArtScope(filter: "i.category = ?", args: [c.rawValue])
			if c == .photos { scope.order = "i.taken_at DESC, i.id" }
			if v == "recent" {
				scope.order = "MAX(i.added_at) DESC"
			} else if let n = Self.views(c).firstIndex(where: { $0.key == v }) {
				scope.skip = n * FolderArt.cells
			} else if let taken = Self.takenRange(v), c == .photos {
				scope.filter += " AND i.taken_at >= ? AND i.taken_at < ?"
				scope.args += [taken.from, taken.to]
			} else if let ids = try facetIDs(c, v) {
				scope.filter = "\(c == .shows ? "i.show_id" : "i.id") IN (\(ids.map(String.init).joined(separator: ",")))"
				scope.args = []
			} else if !v.isEmpty {
				return nil
			}
			return scope
		case "D":
			let d = try dir(id)
			return ArtScope(filter: """
				i.category = ? AND i.dir_id IN (WITH RECURSIVE sub (id) AS (SELECT ? UNION
				SELECT d.id FROM dir d JOIN sub ON d.parent_id = sub.id) SELECT id FROM sub)
				""", args: [d.category.rawValue, d.id])
		case "S":
			let (show, season) = try parseShow(id)
			var scope = ArtScope(filter: "i.show_id = ?", args: [show], order: "i.season, i.episode")
			if let season {
				scope.filter += " AND COALESCE(i.season, 0) = ?"
				scope.args.append(season)
			}
			return scope
		case "A", "B", "G":
			guard let n = Int64(id.dropFirst()) else { return nil }
			let filter = switch id.first {
			case "A": "i.album_id IN (SELECT id FROM album WHERE artist_id = ?)"
			case "B": "i.album_id = ?"
			default: "i.genre_id = ?"
			}
			return ArtScope(filter: filter, args: [n], order: "i.album_id")
		default:
			return nil
		}
	}
}

/// Collages for folders that have no picture of their own. They are drawn on request from small cached pictures.
nonisolated enum FolderArt {
	static let cells = 4

	static func path(_ id: String) -> String {
		"/folder/\(Data(id.utf8).base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: ""))/tn.jpg"
	}

	/// The object ID in a path made by path(_:). IDs may hold any text (genres, actors), slashes included.
	static func id(_ token: String) -> String? {
		let s = token.replacing("-", with: "+").replacing("_", with: "/")
		return Data(base64Encoded: s + String(repeating: "=", count: (4 - s.count % 4) % 4)).flatMap { String(data: $0, encoding: .utf8) }
	}

	/// Two by two pictures in the shape of the first one; two or three pictures repeat, a single one stays whole.
	static func collage(_ files: [URL], _ size: RenditionSize) -> Data? {
		let images = files.prefix(cells).compactMap { url in
			CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
		}
		guard let first = images.first else { return nil }
		guard images.count > 1 else { return jpeg(first) }
		let aspect = min(max(Double(first.width) / Double(first.height), 2.0 / 3), 16.0 / 9)
		let side = Double(min(size.width, size.height))
		let w = Int(aspect < 1 ? side * aspect : side) / 2 * 2, h = Int(aspect < 1 ? side : side / aspect) / 2 * 2
		guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
		                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
		ctx.interpolationQuality = .high
		let order = switch images.count {
		case 2: [0, 1, 1, 0]
		case 3: [0, 1, 2, 0]
		default: [0, 1, 2, 3]
		}
		for (cell, n) in order.enumerated() {
			let rect = CGRect(x: cell % 2 * (w / 2), y: (1 - cell / 2) * (h / 2), width: w / 2, height: h / 2)
			let image = images[n]
			// Fills the cell and cuts off what sticks out.
			let scale = max(rect.width / Double(image.width), rect.height / Double(image.height))
			let fit = CGSize(width: Double(image.width) * scale, height: Double(image.height) * scale)
			ctx.saveGState()
			ctx.clip(to: rect)
			ctx.draw(image, in: CGRect(x: rect.midX - fit.width / 2, y: rect.midY - fit.height / 2, width: fit.width, height: fit.height))
			ctx.restoreGState()
		}
		return ctx.makeImage().flatMap(jpeg)
	}

	private static func jpeg(_ image: CGImage) -> Data? {
		let data = NSMutableData()
		guard let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
		CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
		return CGImageDestinationFinalize(out) ? data as Data : nil
	}
}
