import Foundation
import Synchronization

/// Browses the index. Object IDs never contain paths:
///
///	"0"             root
///	"C<category>"   category, "C<category>/<view>" its views (all, shows, recent, years, genres, actors, folders, dates,
///	                py<year>, pm<year>-<month>, artists, albums) and groups (y:<year>, g:<genre>, a:<actor>)
///	"D<id>/<category>" folder, as far as it holds that category
///	"S<id>"         show, "S<id>/<season>" season
///	"A<id>" "B<id>" "G<id>"  artist, album, genre
///	"I<id>"         media item, served at /media/<id>.<ext>
nonisolated struct LibraryCatalog: Sendable {
	let db: Database
	let libraries: [IndexedLibrary]
	/// Videos get a frame as thumbnail.
	var videoArt = false
	let pathGuard: PathGuard
	private let facets = FacetCache()

	init(db: Database, libraries: [IndexedLibrary], videoArt: Bool = false) {
		self.db = db
		self.libraries = libraries
		self.videoArt = videoArt
		pathGuard = PathGuard(roots: libraries.flatMap(\.paths))
	}
	static let recentLimit = 50

	static let classAlbum = "object.container.album.musicAlbum"
	static let classArtist = "object.container.person.musicArtist"
	static let classGenre = "object.container.genre.musicGenre"
	static let classPhotoAlbum = "object.container.album.photoAlbum"

	static func views(_ c: MediaCategory) -> [(key: String, title: String)] {
		let groups = [("years", String(localized: "By Year")), ("genres", String(localized: "By Genre")), ("actors", String(localized: "By Actor")), ("folders", String(localized: "Folders"))]
		return switch c {
		case .movies: [("all", String(localized: "All Movies")), ("recent", String(localized: "Recently Added"))] + groups
		case .shows: [("shows", String(localized: "All Shows")), ("recent", String(localized: "Recently Added"))] + groups
		case .videos: [("folders", String(localized: "Folders")), ("recent", String(localized: "Recently Added"))]
		case .photos: [("dates", String(localized: "By Date")), ("folders", String(localized: "Folders"))]
		case .music: [("artists", String(localized: "Artists")), ("albums", String(localized: "Albums")), ("genres", String(localized: "Genres")), ("folders", String(localized: "Folders"))]
		}
	}

	/// The views split by a property of movies and shows; without metadata some stay empty and are not listed.
	private enum Facet: String {
		case years, genres, actors

		var prefix: String {
			switch self {
			case .years: "y:"
			case .genres: "g:"
			case .actors: "a:"
			}
		}

		var column: String {
			switch self {
			case .years: "year"
			case .genres: "genres"
			case .actors: "cast"
			}
		}
	}

	private static func facet(_ c: MediaCategory, _ view: String) -> Facet? {
		c == .movies || c == .shows ? Facet(rawValue: view) : nil
	}

	/// counted: false leaves out childCount, which means listing the container once more.
	func metadata(_ id: String, counted: Bool = true) throws(UPnPError) -> CatalogObject {
		try mapErrors { try objectMetadata(id, counted: counted) }
	}

	func children(_ id: String, start: Int, count: Int) throws(UPnPError) -> (objects: [CatalogObject], total: Int) {
		try mapErrors {
			do { return try list(id, start, count) } catch is IsItem { throw UPnPError.noSuchObject }
		}
	}

	/// The item behind a media URL path such as "123.mkv".
	func media(_ name: Substring) -> CatalogObject? {
		guard let n = Int64(name.prefix { $0 != "." }), var o = try? items("", .folder, "i.id = ?", "i.id", 0, 1, [n]).first else { return nil }
		// Whatever the index says, a file outside the libraries is never served.
		if let p = o.path {
			guard let real = pathGuard.allowed(p) else { return nil }
			o.path = real
		}
		if let sub = o.subtitle { o.subtitle = pathGuard.allowed(sub) }
		return o
	}

	/// The episode after item id in the same show.
	func nextEpisode(_ id: String) -> CatalogObject? {
		guard id.first == "I", let n = Int64(id.dropFirst()) else { return nil }
		return try? items("", .recent, """
			i.show_id = (SELECT show_id FROM item WHERE id = ?)
			AND (i.season, i.episode) > (SELECT COALESCE(season, 0), COALESCE(episode, 0) FROM item WHERE id = ?)
			""", "i.season, i.episode", 0, 1, [n, n]).first
	}

	/// Shows whose name and playable items whose title contain every word of q, ignoring case and diacritics.
	func search(_ q: String, limit: Int = 100) -> [CatalogObject] {
		let words = Self.fold(q).split(separator: " ").map(String.init)
		guard !words.isEmpty else { return [] }
		// Every word must occur in the folded text kept in the index (see the search columns) and instr has no wildcards.
		let terms = words.prefix(8)
		let args: [any SQLBindable] = terms.map { $0 }
		let contains = { (haystack: String) in terms.map { _ in "instr(\(haystack), ?) > 0" }.joined(separator: " AND ") }
		do {
			let shows = try db.query("""
				SELECT s.id, COALESCE(ms.title, s.name), COUNT(i.id), ms.id, ms.poster, ms.overview, ms.genres, s.name
				FROM show s JOIN item i ON i.show_id = s.id \(Self.showMeta)
				WHERE \(contains("s.search || ' ' || IFNULL(ms.search, '')")) GROUP BY s.id ORDER BY COALESCE(ms.sort_title, s.sort_name)
				""", args) { r in showContainer(r, parent: "Cshows/shows") }
			let ids = try db.query("""
				SELECT i.id FROM item i LEFT JOIN show s ON s.id = i.show_id \(Self.movieMeta)
				WHERE i.category != 'photos' AND \(contains("i.search || ' ' || IFNULL(m.search, '')")) ORDER BY \(Self.titleOrder) LIMIT ?
				""", args + [limit]) { $0.int64(0) }
			let found = ids.isEmpty ? [] : try items("", .recent, "i.id IN (\(ids.map(String.init).joined(separator: ",")))",
			                                         Self.titleOrder, 0, limit, [])
			return Array((shows + found).prefix(limit))
		} catch {
			AppLog.library.error("search failed: \(error, privacy: .public)")
			return []
		}
	}

	static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

	// MARK: -

	private struct IsItem: Error {}

	private func mapErrors<T>(_ body: () throws -> T) throws(UPnPError) -> T {
		do {
			return try body()
		} catch let e as UPnPError {
			throw e
		} catch {
			AppLog.library.error("browse failed: \(error, privacy: .public)")
			throw .actionFailed
		}
	}

	private func container(_ id: String, _ parent: String, _ title: String, _ count: Int?, _ cls: String? = nil) -> CatalogObject {
		CatalogObject(id: id, parentID: parent, title: title, isContainer: true, childCount: count, upnpClass: cls)
	}

	private func page(_ all: [CatalogObject], _ start: Int, _ count: Int) -> ([CatalogObject], Int) {
		Self.slice(all, start, count)
	}

	private static func slice<T>(_ all: [T], _ start: Int, _ count: Int) -> ([T], Int) {
		let from = min(start, all.count)
		return (Array(all[from...].prefix(count == 0 ? all.count : count)), all.count)
	}

	private func categoryID(_ c: MediaCategory) -> String { "C\(c.rawValue)" }

	/// The categories that have something to show.
	private func categories() throws -> [MediaCategory] {
		let used = Set(try db.query("SELECT DISTINCT category FROM item") { $0.text(0) })
		return MediaCategory.allCases.filter { used.contains($0.rawValue) }
	}

	private func objectMetadata(_ id: String, counted: Bool) throws -> CatalogObject {
		if id == "0" { return container("0", "-1", "MinorDLNA", try categories().count) }
		var total: Int?
		if counted { do { total = try list(id, 0, 1).1 } catch is IsItem {} }
		switch id.first {
		case "C":
			return try categoryMetadata(id, total)
		case "D":
			let d = try dir(id)
			return container(id, d.parentID, d.name, total)
		case "S":
			let (show, season) = try parseShow(id)
			guard let name = try db.one("SELECT name FROM show WHERE id = ?", show, map: { $0.text(0) }) else { throw UPnPError.noSuchObject }
			if let season { return container(id, "S\(show)", Self.seasonTitle(season), total) }
			let parent = "\(categoryID(.shows))/shows"
			return try db.one("""
				SELECT s.id, COALESCE(ms.title, s.name), ?, ms.id, ms.poster, ms.overview, ms.genres FROM show s \(Self.showMeta) WHERE s.id = ?
				""", total ?? 0, show) { showContainer($0, parent: parent) } ?? container(id, parent, name, total)
		case "A", "B", "G":
			return try musicMetadata(id, total)
		case "I":
			guard let o = media(id.dropFirst()) else { throw UPnPError.noSuchObject }
			return o
		default:
			throw UPnPError.noSuchObject
		}
	}

	private func categoryMetadata(_ id: String, _ total: Int?) throws -> CatalogObject {
		let (c, v) = try parseCategory(id)
		if v.isEmpty { return container(id, "0", c.title, total) }
		let base = categoryID(c)
		var parent = base
		var title = Self.views(c).first { $0.key == v }?.title ?? v
		if v.hasPrefix("py") {
			(parent, title) = (base + "/dates", String(v.dropFirst(2)))
		} else if v.hasPrefix("pm") {
			(parent, title) = (base + "/py" + v.dropFirst(2).prefix(4), Self.monthTitle(v.dropFirst(2)))
		} else if let f = [Facet.years, .genres, .actors].first(where: { v.hasPrefix($0.prefix) }) {
			(parent, title) = ("\(base)/\(f.rawValue)", String(v.dropFirst(2)))
		}
		return container(id, parent, title, total, v.hasPrefix("pm") ? Self.classPhotoAlbum : nil)
	}

	private func list(_ id: String, _ start: Int, _ count: Int) throws -> ([CatalogObject], Int) {
		if id == "0" { return page(try categories().map { container(categoryID($0), "0", $0.title, nil) }, start, count) }
		switch id.first {
		case "C":
			let (c, v) = try parseCategory(id)
			return try categoryChildren(c, id, v, start, count)
		case "D":
			let d = try dir(id)
			return try dirChildren(id, d.id, d.category, start, count)
		case "S":
			let (show, season) = try parseShow(id)
			if let season {
				return try itemPage(id, .season, "i.show_id = ? AND i.season = ?", "i.episode, i.sort_title", start, count, [show, season])
			}
			return try groups(id, "SELECT COALESCE(season, 0), COUNT(*) FROM item WHERE show_id = ? GROUP BY 1 ORDER BY 1", [show], start, count) {
				("\(id)/\($0)", Self.seasonTitle(Int($0)))
			}
		case "A", "B", "G":
			return try musicChildren(id, start, count)
		case "I":
			throw IsItem()
		default:
			throw UPnPError.noSuchObject
		}
	}

	private func categoryChildren(_ c: MediaCategory, _ id: String, _ v: String, _ start: Int, _ count: Int) throws -> ([CatalogObject], Int) {
		let base = categoryID(c), cat = c.rawValue
		if let f = Self.facet(c, v) { return try facetGroups(c, f, start, count) }
		switch v {
		case "":
			let views = try Self.views(c).filter { view in
				// Music without tags has no genres to list.
				if c == .music, view.key == "genres" { return try db.one("SELECT 1 FROM genre LIMIT 1") { _ in true } ?? false }
				return try Self.facet(c, view.key).map { try hasFacet(c, $0) } ?? true
			}
			return page(views.map { container("\(id)/\($0.key)", id, $0.title, nil) }, start, count)
		case "folders":
			return try folders(c, id, start, count)
		case "all" where c == .movies:
			return try itemPage(id, .movie, "i.category = ?", Self.titleOrder, start, count, [cat])
		case "recent":
			guard start < Self.recentLimit else { return ([], Self.recentLimit) }
			let n = count == 0 ? Self.recentLimit - start : min(count, Self.recentLimit - start)
			let (objs, total) = try itemPage(id, .recent, "i.category = ?", "i.added_at DESC, i.id DESC", start, n, [cat])
			return (objs, min(total, Self.recentLimit))
		case "shows" where c == .shows:
			return page(try shows(parent: id), start, count)
		case "dates" where c == .photos:
			return try groups(id, """
				SELECT CAST(strftime('%Y', taken_at, 'unixepoch', 'localtime') AS INTEGER) y, COUNT(*)
				FROM item WHERE category = ? AND taken_at IS NOT NULL GROUP BY y ORDER BY y DESC
				""", [cat], start, count) { ("\(base)/py\($0)", String($0)) }
		case "artists" where c == .music:
			return try named(id, "A", """
				SELECT ar.id, ar.name, COUNT(DISTINCT i.album_id) FROM artist ar JOIN item i ON i.artist_id = ar.id
				GROUP BY ar.id ORDER BY ar.sort_name
				""", [], start, count, Self.classArtist)
		case "genres" where c == .music:
			return try named(id, "G", """
				SELECT g.id, g.name, COUNT(DISTINCT i.album_id) FROM genre g JOIN item i ON i.genre_id = g.id
				GROUP BY g.id ORDER BY g.sort_name
				""", [], start, count, Self.classGenre)
		case "albums" where c == .music:
			return try albums(id, "1", "al.sort_title", [], start, count)
		default:
			if let ids = try facetIDs(c, v) {
				let list = ids.map(String.init).joined(separator: ",")
				if c == .shows { return page(try shows(parent: id, filter: "s.id IN (\(list))"), start, count) }
				return try itemPage(id, .movie, "i.id IN (\(list))", Self.titleOrder, start, count, [])
			}
			if c == .photos, v.hasPrefix("py"), let y = Int(v.dropFirst(2)), Self.years.contains(y) {
				let (from, to) = Self.takenRange(v) ?? (0, 0)
				return try groups(id, """
					SELECT CAST(strftime('%m', taken_at, 'unixepoch', 'localtime') AS INTEGER) m, COUNT(*)
					FROM item WHERE category = ? AND taken_at >= ? AND taken_at < ? GROUP BY m ORDER BY m
					""", [cat, from, to], start, count, Self.classPhotoAlbum) {
					let ym = String(format: "%04d-%02d", y, $0)
					return ("\(base)/pm\(ym)", Self.monthTitle(Substring(ym)))
				}
			}
			if c == .photos, v.hasPrefix("pm"), let (from, to) = Self.takenRange(v) {
				return try itemPage(id, .folder, "i.category = ? AND i.taken_at >= ? AND i.taken_at < ?", "i.taken_at, i.sort_title",
				                    start, count, [cat, from, to])
			}
			throw UPnPError.noSuchObject
		}
	}

	private func shows(parent: String, filter: String = "1") throws -> [CatalogObject] {
		try db.query("""
			SELECT s.id, COALESCE(ms.title, s.name), COUNT(i.id), ms.id, ms.poster, ms.overview, ms.genres
			FROM show s JOIN item i ON i.show_id = s.id \(Self.showMeta)
			WHERE \(filter) GROUP BY s.id ORDER BY COALESCE(ms.sort_title, s.sort_name)
			""") { r in showContainer(r, parent: parent) }
	}

	/// What a facet is read from: movies with their metadata, or shows with theirs.
	private func facetSource(_ c: MediaCategory, _ f: Facet) -> (id: String, value: String, from: String) {
		c == .movies
			? ("i.id", f == .years ? "COALESCE(m.year, i.year)" : "m.\(f.column)", "item i \(Self.movieMeta) WHERE i.category = 'movies' AND")
			: ("s.id", "ms.\(f.column)", "show s \(Self.showMeta) WHERE")
	}

	private func hasFacet(_ c: MediaCategory, _ f: Facet) throws -> Bool {
		let source = facetSource(c, f)
		return try db.one("SELECT 1 FROM \(source.from) \(source.value) <> '' LIMIT 1") { _ in true } ?? false
	}

	/// The values of a facet, kept until the index changes.
	private func facetIndex(_ c: MediaCategory, _ f: Facet) throws -> FacetIndex {
		// Changes with every commit of another connection, which is how the scanner and metadata write.
		let version = try db.one("PRAGMA data_version") { $0.int64(0) } ?? 0
		let key = "\(c.rawValue)/\(f.rawValue)"
		if let hit = facets.get(key, version) { return hit }
		let source = facetSource(c, f)
		var values: [String: [Int64]] = [:]
		for (id, text) in try db.query("SELECT \(source.id), \(source.value) FROM \(source.from) \(source.value) <> ''",
		                               map: { ($0.int64(0), $0.text(1)) }) {
			for value in Set(text.components(separatedBy: ", ")) where !value.isEmpty { values[value, default: []].append(id) }
		}
		// Newest years first, genres and actors by name.
		let order = f == .years ? values.keys.sorted(by: >)
			: values.keys.map { (key: Names.sortKey($0), name: $0) }.sorted { $0.key < $1.key }.map(\.name)
		let index = FacetIndex(values: values, order: order)
		facets.set(key, version, index)
		return index
	}

	/// The movies or shows in a group such as "y:1999"; nil when v is not a group.
	func facetIDs(_ c: MediaCategory, _ v: String) throws -> [Int64]? {
		guard c == .movies || c == .shows, let f = [Facet.years, .genres, .actors].first(where: { v.hasPrefix($0.prefix) }) else { return nil }
		guard let ids = try facetIndex(c, f).values[String(v.dropFirst(2))] else { throw UPnPError.noSuchObject }
		return ids
	}

	private func facetGroups(_ c: MediaCategory, _ f: Facet, _ start: Int, _ count: Int) throws -> ([CatalogObject], Int) {
		let index = try facetIndex(c, f)
		let parent = "\(categoryID(c))/\(f.rawValue)"
		let (names, total) = Self.slice(index.order, start, count)
		return (names.map { container("\(categoryID(c))/\(f.prefix)\($0)", parent, $0, index.values[$0]?.count) }, total)
	}

	/// Folders that hold items of the category, directly or deeper.
	private static let usedDirs = """
		WITH RECURSIVE used (id) AS (SELECT dir_id FROM item WHERE category = ?
		UNION SELECT d.parent_id FROM dir d JOIN used u ON d.id = u.id WHERE d.parent_id IS NOT NULL)
		"""

	/// Added folders that hold items of the category, in the order of the settings.
	private func roots(_ c: MediaCategory) throws -> [(id: Int64, name: String)] {
		let order = libraries.flatMap { lib in lib.paths.map { "\(lib.id)\0\($0)" } }
		return try db.query("""
			\(Self.usedDirs) SELECT id, name, library_id, root FROM dir WHERE parent_id IS NULL AND id IN used
			""", c.rawValue) { (id: $0.int64(0), name: $0.text(1), at: order.firstIndex(of: "\($0.int64(2))\0\($0.text(3))") ?? .max) }
			.sorted { $0.at < $1.at }
			.map { ($0.id, $0.name) }
	}

	/// The single root's contents, or one container per added folder.
	private func folders(_ c: MediaCategory, _ id: String, _ start: Int, _ count: Int) throws -> ([CatalogObject], Int) {
		let roots = try roots(c)
		if roots.count == 1 { return try dirChildren(id, roots[0].id, c, start, count) }
		return page(roots.map { container("D\($0.id)/\(c.rawValue)", id, $0.name, nil) }, start, count)
	}

	private func dirChildren(_ id: String, _ dirID: Int64, _ c: MediaCategory, _ start: Int, _ count: Int) throws -> ([CatalogObject], Int) {
		let args: [any SQLBindable] = [c.rawValue, dirID]
		let sub = "FROM dir WHERE parent_id = ? AND id IN used"
		let nDirs = try db.query("\(Self.usedDirs) SELECT COUNT(*) \(sub)", args) { $0.int(0) }.first ?? 0
		var out: [CatalogObject] = []
		if start < nDirs {
			let limit = count > 0 ? min(nDirs - start, count) : nDirs - start
			out = try db.query("\(Self.usedDirs) SELECT id, name \(sub) ORDER BY sort_name LIMIT ? OFFSET ?", args + [limit, start]) {
				container("D\($0.int64(0))/\(c.rawValue)", id, $0.text(1), nil)
			}
		}
		let filter = "i.dir_id = ? AND i.category = ?"
		let itemArgs: [any SQLBindable] = [dirID, c.rawValue]
		let itemCount = count > 0 ? count - out.count : 0
		if count > 0, itemCount == 0 { // page filled by folders; still need the total
			return (out, nDirs + (try db.query("SELECT COUNT(*) FROM item i WHERE \(filter)", itemArgs) { $0.int(0) }.first ?? 0))
		}
		let (items, nItems) = try itemPage(id, .folder, filter, "i.sort_title", max(start - nDirs, 0), itemCount, itemArgs)
		return (out + items, nDirs + nItems)
	}

	// MARK: Music

	private func albums(_ parent: String, _ filter: String, _ order: String, _ args: [any SQLBindable], _ start: Int, _ count: Int)
		throws -> ([CatalogObject], Int) {
		let all = try db.query("""
			SELECT al.id, al.title, ar.name, COUNT(i.id), MIN(CASE WHEN i.has_art THEN i.id END) FROM album al
			JOIN artist ar ON ar.id = al.artist_id JOIN item i ON i.album_id = al.id WHERE \(filter) GROUP BY al.id ORDER BY \(order)
			""", args) { r in
			var o = container("B\(r.int64(0))", parent, r.text(1), r.int(3), Self.classAlbum)
			o.artist = AudioMeta.displayed(artist: r.text(2))
			o.artItem = r.isNull(4) ? nil : r.int64(4)
			return o
		}
		return page(all, start, count)
	}

	private func musicChildren(_ id: String, _ start: Int, _ count: Int) throws -> ([CatalogObject], Int) {
		guard let n = Int64(id.dropFirst()) else { throw UPnPError.noSuchObject }
		_ = try musicMetadata(id, nil)
		switch id.first {
		case "A": return try albums(id, "al.artist_id = ?", "al.year, al.sort_title", [n], start, count)
		case "G": return try albums(id, "al.id IN (SELECT album_id FROM item WHERE genre_id = ?)", "al.sort_title", [n], start, count)
		default: return try itemPage(id, .folder, "i.album_id = ?", "COALESCE(i.disc, 1), COALESCE(i.track, 0), i.sort_title", start, count, [n])
		}
	}

	private func musicMetadata(_ id: String, _ total: Int?) throws -> CatalogObject {
		guard let n = Int64(id.dropFirst()) else { throw UPnPError.noSuchObject }
		switch id.first {
		case "A", "G":
			let table = id.first == "A" ? "artist" : "genre"
			guard let name = try db.one("SELECT name FROM \(table) WHERE id = ?", n, map: { $0.text(0) }) else { throw UPnPError.noSuchObject }
			return container(id, "\(categoryID(.music))/\(table)s", AudioMeta.displayed(artist: name), total, id.first == "A" ? Self.classArtist : Self.classGenre)
		default:
			guard var o = try albums("", "al.id = ?", "al.id", [n], 0, 1).0.first else { throw UPnPError.noSuchObject }
			o.parentID = "\(categoryID(.music))/albums"
			if let total { o.childCount = total }
			return o
		}
	}

	// MARK: Items

	private enum TitleContext { case folder, movie, season, recent }

	private func groups(_ parent: String, _ sql: String, _ args: [any SQLBindable], _ start: Int, _ count: Int, _ cls: String? = nil,
	                    _ make: (Int64) -> (String, String)) throws -> ([CatalogObject], Int) {
		let all = try db.query(sql, args) { r in
			let (id, title) = make(r.int64(0))
			return container(id, parent, title, r.int(1), cls)
		}
		return page(all, start, count)
	}

	private func named(_ parent: String, _ prefix: String, _ sql: String, _ args: [any SQLBindable], _ start: Int, _ count: Int,
	                   _ cls: String? = nil) throws -> ([CatalogObject], Int) {
		page(try db.query(sql, args) { r in
			container("\(prefix)\(r.int64(0))", parent, prefix == "A" ? AudioMeta.displayed(artist: r.text(1)) : r.text(1), r.int(2), cls)
		}, start, count)
	}

	private func itemPage(_ parent: String, _ tc: TitleContext, _ filter: String, _ order: String, _ start: Int, _ count: Int,
	                      _ args: [any SQLBindable]) throws -> ([CatalogObject], Int) {
		let total = try db.query("SELECT COUNT(*) FROM item i WHERE \(filter)", args) { $0.int(0) }.first ?? 0
		return (try items(parent, tc, filter, order, start, count > 0 ? count : -1, args), total)
	}

	private func items(_ parent: String, _ tc: TitleContext, _ filter: String, _ order: String, _ start: Int, _ limit: Int,
	                   _ args: [any SQLBindable]) throws -> [CatalogObject] {
		try db.query("""
			SELECT i.id, i.library_id, i.dir_id, i.path, i.name, i.size, i.mtime, i.title, i.year, i.season, i.episode,
			i.episode_title, i.duration_ms, i.width, i.height, s.name, i.taken_at, i.artist, al.title, g.name, i.track, i.subtitle,
			i.orientation, i.has_art, i.container, i.video_codec, i.audio_codec, i.pix_fmt, i.audio_channels,
			m.id, m.title, m.year, m.overview, m.genres, m.director, m.cast, m.poster, ms.title, p.position_ms, p.watched, i.category
			FROM item i LEFT JOIN show s ON s.id = i.show_id LEFT JOIN album al ON al.id = i.album_id LEFT JOIN genre g ON g.id = i.genre_id
			LEFT JOIN play_state p ON p.path = i.path
			\(Self.movieMeta) \(Self.showMeta)
			WHERE \(filter) ORDER BY \(order) LIMIT ? OFFSET ?
			""", args + [limit, start]) { r in
			let id = r.int64(0), name = r.text(4), category = MediaCategory(rawValue: r.text(40)) ?? .videos
			let folder = "D\(r.int64(2))/\(category.rawValue)"
			var o = CatalogObject(id: "I\(id)", parentID: parent.isEmpty ? folder : parent, title: r.text(7), isContainer: false)
			o.path = r.text(3)
			o.indexPath = o.path
			o.format = MediaFormat.lookup(name)
			o.size = r.int64(5)
			o.modified = Date(timeIntervalSince1970: TimeInterval(r.int64(6)))
			o.year = r.optInt(8)
			o.durationMs = r.optInt(12)
			o.width = r.optInt(13)
			o.height = r.optInt(14)
			o.taken = r.optInt(16).map { Date(timeIntervalSince1970: TimeInterval($0)) }
			o.artist = r.optText(17)
			o.album = r.optText(18)
			o.genre = r.optText(19)
			o.track = r.optInt(20)
			o.subtitle = r.optText(21)
			o.orientation = r.optInt(22)
			o.container = r.optText(24)
			o.videoCodec = r.optText(25)
			o.audioCodec = r.optText(26)
			o.pixFmt = r.optText(27)
			o.channels = r.optInt(28)
			o.positionMs = r.optInt(38) ?? 0
			o.watched = r.bool(39)
			if r.bool(23) || (videoArt && o.format?.kind == .video) { o.artItem = id }
			if let mid = r.optInt(29).map(Int64.init) {
				o.title = r.optText(30) ?? o.title
				o.year = r.optInt(31) ?? o.year
				o.overview = r.optText(32)
				o.genre = r.optText(33) ?? o.genre
				o.director = r.optText(34)
				o.cast = r.optText(35)?.components(separatedBy: ", ") ?? []
				if r.bool(36) { o.poster = mid }
			}
			o.title = Self.displayTitle(category, tc, o.title, year: o.year, show: r.optText(37) ?? r.optText(15), season: r.optInt(9) ?? 0,
			                            episode: r.optInt(10) ?? 0, episodeTitle: r.optText(11))
			return o
		}
	}

	/// Matched metadata of a movie (file title|year) or a show (name|); join after item i, show s.
	static let movieMeta = """
		LEFT JOIN title_match m ON m.kind = 'movies' AND m.status IN (1, 2) AND m.query = i.title || '|' || IFNULL(i.year, '')
		AND i.category = 'movies'
		"""
	static let showMeta = "LEFT JOIN title_match ms ON ms.kind = 'shows' AND ms.status IN (1, 2) AND ms.query = s.name || '|'"
	/// Movies sort by their matched (Czech) title.
	static let titleOrder = "COALESCE(m.sort_title, i.sort_title)"

	private func showContainer(_ r: Row, parent: String) -> CatalogObject {
		var o = container("S\(r.int64(0))", parent, r.text(1), r.int(2))
		if r.bool(4) { o.poster = r.optInt(3).map(Int64.init) }
		o.overview = r.optText(5)
		o.genre = r.optText(6)
		return o
	}

	private static func displayTitle(_ c: MediaCategory, _ tc: TitleContext, _ title: String, year: Int?, show: String?,
	                                 season: Int, episode: Int, episodeTitle: String?) -> String {
		if c == .movies, let year { return "\(title) (\(year))" }
		guard c == .shows, let show else { return title }
		var code = String(format: "S%02dE%02d", season, episode)
		switch tc {
		case .season: code = episodeTitle == nil ? String(localized: "Episode \(episode)") : String(format: "%02d.", episode)
		case .recent, .folder: code = "\(show) \(code)"
		case .movie: break
		}
		return episodeTitle.map { "\(code) \($0)" } ?? code
	}

	// MARK: IDs

	func parseCategory(_ id: String) throws -> (MediaCategory, String) {
		let parts = id.dropFirst().split(separator: "/", maxSplits: 1)
		guard let c = parts.first.flatMap({ MediaCategory(rawValue: String($0)) }) else { throw UPnPError.noSuchObject }
		return (c, parts.count > 1 ? String(parts[1]) : "")
	}

	func parseShow(_ id: String) throws -> (Int64, Int?) {
		let parts = id.dropFirst().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
		guard let show = Int64(parts[0]) else { throw UPnPError.noSuchObject }
		if parts.count == 1 { return (show, nil) }
		guard let season = Int(parts[1]) else { throw UPnPError.noSuchObject }
		return (show, season)
	}

	func dir(_ id: String) throws -> (id: Int64, name: String, category: MediaCategory, parentID: String) {
		let parts = id.dropFirst().split(separator: "/")
		guard parts.count == 2, let n = Int64(parts[0]), let c = MediaCategory(rawValue: String(parts[1])),
		      let (name, parent, parentIsRoot) = try db.one("""
		      	SELECT d.name, d.parent_id, p.parent_id IS NULL FROM dir d LEFT JOIN dir p ON p.id = d.parent_id WHERE d.id = ?
		      	""", n, map: { ($0.text(0), $0.optInt(1), $0.bool(2)) }) else { throw UPnPError.noSuchObject }
		// With one folder its root is the "folders" view itself, so its children point there.
		let folders = "\(categoryID(c))/folders"
		guard let parent else { return (n, name, c, folders) }
		if parentIsRoot, try roots(c).count == 1 { return (n, name, c, folders) }
		return (n, name, c, "D\(parent)/\(c.rawValue)")
	}
}

// MARK: Dates

nonisolated extension LibraryCatalog {
	private static let months = [
		String(localized: "January"), String(localized: "February"), String(localized: "March"), String(localized: "April"),
		String(localized: "May"), String(localized: "June"), String(localized: "July"), String(localized: "August"),
		String(localized: "September"), String(localized: "October"), String(localized: "November"), String(localized: "December"),
	]

	/// Years an object ID may ask for; the calendar arithmetic does not take any number.
	private static let years = 0...9999

	static func seasonTitle(_ n: Int) -> String { n == 0 ? String(localized: "Specials") : String(localized: "Season \(n)") }

	/// "2023-05" → "May 2023".
	static func monthTitle(_ ym: Substring) -> String {
		guard let (y, m) = parseYM(ym) else { return String(ym) }
		return "\(months[m - 1]) \(String(y))"
	}

	static func parseYM(_ ym: Substring) -> (Int, Int)? {
		let p = ym.split(separator: "-")
		guard p.count == 2, let y = Int(p[0]), let m = Int(p[1]), years.contains(y), (1...12).contains(m) else { return nil }
		return (y, m)
	}

	/// The time span of a photo view, "py<year>" or "pm<year>-<month>".
	static func takenRange(_ v: String) -> (from: Int64, to: Int64)? {
		if v.hasPrefix("py"), let y = Int(v.dropFirst(2)), years.contains(y) { return (localDate(y, 1), localDate(y + 1, 1)) }
		guard v.hasPrefix("pm"), let (y, m) = parseYM(v.dropFirst(2)) else { return nil }
		return (localDate(y, m), m == 12 ? localDate(y + 1, 1) : localDate(y, m + 1))
	}

	/// Unix time of local midnight on the first of a month, so the taken_at index can be used.
	private static func localDate(_ y: Int, _ m: Int) -> Int64 {
		Int64(Calendar.current.date(from: DateComponents(year: y, month: m, day: 1))?.timeIntervalSince1970 ?? 0)
	}
}

nonisolated extension MediaCategory {
	var title: String {
		switch self {
		case .movies: String(localized: "Movies")
		case .shows: String(localized: "Shows")
		case .videos: String(localized: "Videos")
		case .photos: String(localized: "Photos")
		case .music: String(localized: "Music")
		}
	}
}

nonisolated private struct FacetIndex: Sendable {
	/// Value → ids of the movies or shows that have it.
	var values: [String: [Int64]]
	var order: [String]
}

nonisolated private final class FacetCache: Sendable {
	private let entries = Mutex<[String: (version: Int64, index: FacetIndex)]>([:])

	func get(_ key: String, _ version: Int64) -> FacetIndex? {
		entries.withLock { $0[key].flatMap { $0.version == version ? $0.index : nil } }
	}

	func set(_ key: String, _ version: Int64, _ index: FacetIndex) {
		entries.withLock { $0[key] = (version, index) }
	}
}
