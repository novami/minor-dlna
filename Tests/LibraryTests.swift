import Foundation
import XCTest
@testable import MinorDLNA
import Synchronization

final class LibraryTests: XCTestCase {
	func testRenamedFolderIsFoundThroughItsBookmark() throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		let before = dir.appending(path: "Filmy"), after = dir.appending(path: "Filmy 2")
		try FileManager.default.createDirectory(at: before, withIntermediateDirectories: true)
		let path = LibraryBookmarks.resolve(try XCTUnwrap(LibraryBookmarks.bookmark(before.path))) ?? before.path
		var libs = LibraryBookmarks.refresh([Library(name: "Filmy", paths: [path])])
		XCTAssertEqual(libs[0].paths, [path])
		XCTAssertNotNil(libs[0].bookmarks?[path])
		try FileManager.default.moveItem(at: before, to: after)
		libs = LibraryBookmarks.refresh(libs)
		XCTAssertEqual(libs[0].paths.map { URL(filePath: $0).lastPathComponent }, ["Filmy 2"])
		XCTAssertNotNil(libs[0].bookmarks?[libs[0].paths[0]])
	}

	/// A library under a symlinked folder: files are served resolved, play state stays with the indexed path.
	func testPlayStateThroughSymlinkedLibrary() throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		let real = dir.appending(path: "real"), link = dir.appending(path: "link")
		try FileManager.default.createDirectory(at: real.appending(path: "Videa"), withIntermediateDirectories: true)
		try Data([0]).write(to: real.appending(path: "Videa/Film.mkv"))
		try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
		let lib = Library(name: "Videa", paths: [link.path + "/Videa"])
		let store = try Store(url: dir.appending(path: "index.sqlite"))
		let libs = try store.syncLibraries([lib]).map { IndexedLibrary(id: $0.value, library: lib) }
		LibraryScanner(store: store, libraries: libs) { _ in }.scanAll(force: true)
		let cat = LibraryCatalog(db: store.reader, libraries: libs)
		let id = try XCTUnwrap(cat.search("Film").first).id
		let o = try XCTUnwrap(cat.media(id.dropFirst()))
		XCTAssertEqual(o.path, PathGuard.resolve(real.appending(path: "Videa/Film.mkv").path))
		try store.savePosition(path: try XCTUnwrap(o.indexPath), positionMs: 5000, durationMs: 60000)
		XCTAssertEqual(try cat.metadata(id).positionMs, 5000)
	}

	func testMovieNames() {
		XCTAssertTrue(Names.movie("Film.Name.2019.1080p.BluRay.x264.mkv") == ("Film Name", 2019))
		XCTAssertTrue(Names.movie("2001 A Space Odyssey (1968).mkv") == ("2001 A Space Odyssey", 1968))
		XCTAssertTrue(Names.movie("Pelíšky.CZ.720p.mkv") == ("Pelíšky", 0))
	}

	func testEpisodeNames() {
		XCTAssertTrue(Names.episode("Přátelé/Přátelé.S02E05.Ten.1080p.mkv") == .init(show: "Přátelé", season: 2, episode: 5, title: "Ten"))
		XCTAssertTrue(Names.episode("Show/Season 1/S01E03.mkv") == .init(show: "Show", season: 1, episode: 3, title: ""))
		XCTAssertTrue(Names.episode("Show 3x07 Konec.avi") == .init(show: "Show", season: 3, episode: 7, title: "Konec"))
		XCTAssertTrue(Names.episode("Show/Série 2/04 Návrat.mkv") == .init(show: "Show", season: 2, episode: 4, title: "Návrat"))
		XCTAssertTrue(Names.episode("Dokument.mkv") == nil)
	}

	func testCategories() {
		let category = { (rel: String, photos: Bool) in LibraryScanner.categorize(.video, root: "/Disk", rel: rel, mostlyPhotos: photos) }
		XCTAssertEqual(category("Film (2019).mkv", false), .movies)
		XCTAssertEqual(category("Sám doma 1 Cz Dabing.mkv", false), .movies)
		XCTAssertEqual(category("Smrtonosná past 1 =1988..-CZ.mkv", false), .movies)
		XCTAssertEqual(category("Show.S01E02.mkv", false), .shows)
		XCTAssertEqual(category("Narozeniny.mkv", false), .videos)
		XCTAssertEqual(category("VID_2023 05.mp4", false), .videos)
		XCTAssertEqual(category("2023-05-01 12.00.00.mp4", false), .videos)
		XCTAssertEqual(category("Dovolená 2023.mp4", true), .videos)
		XCTAssertEqual(LibraryScanner.categorize(.video, root: "/Show", rel: "Season 1/02 Díl.mkv", mostlyPhotos: false), .shows)
		XCTAssertTrue(Names.isArtwork("/a/poster.jpg") && Names.isArtwork("/a/Film-fanart.jpg") && !Names.isArtwork("/a/IMG_1.jpg"))
	}

	func testCzechNaturalSort() {
		let sorted = ["Žába", "zebra", "Část 10", "Část 9", "Cesta", "Řeka", "rak"].sorted { Names.sortKey($0) < Names.sortKey($1) }
		XCTAssertTrue(sorted == ["Cesta", "Část 9", "Část 10", "rak", "Řeka", "zebra", "Žába"])
	}

	func testScanShows() throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		let root = dir.appending(path: "Seriály")
		try FileManager.default.createDirectory(at: root.appending(path: "Show/Season 1"), withIntermediateDirectories: true)
		for name in ["Show/Season 1/02 Druhý.mkv", "Show/Season 1/01 První.mkv", "Show/Season 1/01 První.cs.srt", "Jiný.S01E01.mkv"] {
			try Data([0]).write(to: root.appending(path: name))
		}
		let lib = Library(name: "Seriály", paths: [root.path(percentEncoded: false).replacingOccurrences(of: #"/$"#, with: "", options: .regularExpression)])
		let store = try Store(url: dir.appending(path: "index.sqlite"))
		let libs = try store.syncLibraries([lib]).map { IndexedLibrary(id: $0.value, library: lib) }
		let scanner = LibraryScanner(store: store, libraries: libs) { _ in }
		scanner.scanAll(force: true)
		let cat = LibraryCatalog(db: store.reader, libraries: libs)

		let shows = try cat.children("Cshows/shows", start: 0, count: 0).objects
		XCTAssertTrue(shows.map(\.title) == ["Jiný", "Show"])
		let seasons = try cat.children(shows[1].id, start: 0, count: 0).objects
		XCTAssertTrue(seasons.map(\.title) == ["Série 1"])
		let eps = try cat.children(seasons[0].id, start: 0, count: 0).objects
		XCTAssertTrue(eps.map(\.title) == ["01. První", "02. Druhý"])
		XCTAssertTrue(eps[0].subtitle?.hasSuffix("01 První.cs.srt") == true)
		XCTAssertTrue(try cat.metadata(eps[0].id).parentID == "D\(try XCTUnwrap(store.reader.one("SELECT id FROM dir WHERE rel = 'Show/Season 1'") { $0.int64(0) }))/shows")
		XCTAssertTrue(store.updateID() == 1)

		try FileManager.default.removeItem(at: root.appending(path: "Jiný.S01E01.mkv"))
		scanner.scanAll(force: true)
		XCTAssertTrue(try cat.children("Cshows/shows", start: 0, count: 0).objects.map(\.title) == ["Show"])
		XCTAssertTrue(try cat.children(seasons[0].id, start: 0, count: 0).objects.map(\.id) == eps.map(\.id))
		XCTAssertTrue(store.updateID() == 2)
	}

	func testFolderWatcher() async throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let root = FolderWatcher.realPath(dir.path(percentEncoded: false))
		let roots = [(root: root, id: Int64(7)), (root: root + "-jiný", id: Int64(8))]
		XCTAssertTrue(FolderWatcher.libraries(for: [root + "/.DS_Store", root + "/Film/._a.mkv"], roots: roots).isEmpty)

		let seen = Mutex<Set<Int64>>([])
		let watcher = FolderWatcher(paths: [root], latency: 0.1) { paths in
			seen.withLock { $0.formUnion(FolderWatcher.libraries(for: paths, roots: roots)) }
		}
		XCTAssertTrue(watcher != nil)
		try await Task.sleep(for: .milliseconds(300))
		try Data([0]).write(to: dir.appending(path: "Film.mkv"))
		for _ in 0..<50 where seen.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(100)) }
		XCTAssertTrue(seen.withLock { $0 } == [7])
		withExtendedLifetime(watcher) {}
	}

	/// A renamed file keeps its watch progress; clearing it starts over.
	func testProgressFollowsRename() throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		let root = dir.appending(path: "Videa")
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		try Data([0]).write(to: root.appending(path: "Staré.mkv"))
		let lib = Library(name: "Videa", paths: [root.path])
		let store = try Store(url: dir.appending(path: "index.sqlite"))
		let libs = try store.syncLibraries([lib]).map { IndexedLibrary(id: $0.value, library: lib) }
		let scanner = LibraryScanner(store: store, libraries: libs) { _ in }
		scanner.scanAll(force: true)
		let cat = LibraryCatalog(db: store.reader, libraries: libs)
		try store.savePosition(path: try XCTUnwrap(cat.search("Staré").first?.indexPath), positionMs: 5000, durationMs: 60000)
		try FileManager.default.moveItem(at: root.appending(path: "Staré.mkv"), to: root.appending(path: "Nové.mkv"))
		scanner.scanAll(force: true)
		let item = try XCTUnwrap(cat.search("Nové").first)
		XCTAssertEqual(item.positionMs, 5000)
		try store.clearPlayState(path: try XCTUnwrap(item.indexPath))
		XCTAssertEqual(try cat.metadata(item.id).positionMs, 0)
	}

	func testScanSymlinkedRoot() throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		let real = dir.appending(path: "real"), link = dir.appending(path: "link"), file = real.appending(path: "Film.mkv")
		try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
		try Data([0]).write(to: file)
		// An old file, so the library is not rescanned just because it may still be copying.
		try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)
		try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
		let lib = Library(name: "Videa", paths: [link.path])
		let store = try Store(url: dir.appending(path: "index.sqlite"))
		let libs = try store.syncLibraries([lib]).map { IndexedLibrary(id: $0.value, library: lib) }
		let scanner = LibraryScanner(store: store, libraries: libs) { _ in }
		scanner.scanAll(force: true)
		let cat = LibraryCatalog(db: store.reader, libraries: libs)
		let item = try XCTUnwrap(cat.search("Film").first)
		XCTAssertEqual(item.path, link.path + "/Film.mkv")
		XCTAssertNotNil(cat.media(item.id.dropFirst()))

		// No folder changed, so the cheap check leaves the library alone.
		try Data([0, 1]).write(to: file)
		scanner.scanAll(force: false)
		XCTAssertEqual(try cat.metadata(item.id).size, 1)
		try Data([0]).write(to: real.appending(path: "Druhý.mkv"))
		scanner.scanAll(force: false)
		XCTAssertEqual(cat.search("Druhý").count, 1)
		XCTAssertEqual(cat.search("druhy").count, 1) // case and diacritics do not matter
		XCTAssertTrue(cat.search("druhy neexistuje").isEmpty)
	}
}

/// Shows group by series and season, a rescan keeps ids, a removed file disappears.

/// FSEvents reports a new file in a library; hidden files do not count.
