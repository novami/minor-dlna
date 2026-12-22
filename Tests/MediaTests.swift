import Foundation
import ImageIO
import XCTest
@testable import MinorDLNA

final class MediaTests: XCTestCase {
	func testProbeTagsMerge() {
		var p = ProbeInfo()
		(p.durationMs, p.audioCodec, p.hasPicture) = (215_250, "flac", true)
		p.tags = ["title": "Píseň", "artist": "Host", "album_artist": "Kapela", "album": "Album", "track": "03/12", "date": "2019-05-01"]
		let m = AudioMeta.merge(AudioMeta.fromLayout(rel: "Složka/Jiné/07 Soubor.flac", path: "/nonexistent/x.flac"), p)
		XCTAssertTrue(m.title == "Píseň" && m.artist == "Host" && m.albumArtist == "Kapela" && m.album == "Album")
		XCTAssertTrue(m.track == 3 && m.year == 2019 && m.hasArt)
	}

	func testMusicLayoutWithoutTags() {
		let m = AudioMeta.fromLayout(rel: "Interpret/Deska/02 - Název.m4a", path: "/nonexistent/x.m4a")
		XCTAssertTrue(m.title == "Název" && m.track == 2 && m.album == "Deska" && m.artist == "Interpret" && m.albumArtist == "Interpret")
	}

	func testPhotoExif() throws {
		let url = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).jpg")
		defer { try? FileManager.default.removeItem(at: url) }
		let ctx = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
		                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
		let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
		CGImageDestinationAddImage(dest, ctx.makeImage()!, [
			kCGImagePropertyOrientation: 6,
			kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2021:07:04 18:30:00"],
		] as CFDictionary)
		XCTAssertTrue(CGImageDestinationFinalize(dest))
		let p = try XCTUnwrap(PhotoInfo.read(url.path))
		XCTAssertTrue(p.width == 40 && p.height == 30 && p.orientation == 6)
		let c = Calendar.current.dateComponents([.year, .month, .day, .hour], from: try XCTUnwrap(p.taken))
		XCTAssertTrue(c.year == 2021 && c.month == 7 && c.day == 4 && c.hour == 18)
	}

	func testProbeMusic() async throws {
		let ffmpeg = try DevTools.ffmpeg()
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		let root = dir.appending(path: "Hudba")
		try FileManager.default.createDirectory(at: root.appending(path: "Složka/Deska"), withIntermediateDirectories: true)
		for (name, tags) in [("Složka/Deska/01 Bez tagů.m4a", [String]()),
		                     ("Složka/Deska/02 Tagy.m4a", ["artist=Host", "album_artist=Kapela", "album=Album", "title=Píseň", "genre=Rock"])] {
			_ = try await DevTools.run(ffmpeg, ["-v", "error", "-f", "lavfi", "-i", "sine=d=1", "-c:a", "aac"]
				+ tags.flatMap { ["-metadata", $0] } + [root.appending(path: name).path], timeout: 30)
		}
		let lib = Library(name: "Hudba", paths: [root.path(percentEncoded: false).replacingOccurrences(of: #"/$"#, with: "", options: .regularExpression)])
		let store = try Store(url: dir.appending(path: "index.sqlite"))
		let libs = try store.syncLibraries([lib]).map { IndexedLibrary(id: $0.value, library: lib) }
		let scanner = LibraryScanner(store: store, libraries: libs) { _ in }
		scanner.scanAll(force: true)
		let cat = LibraryCatalog(db: store.reader, libraries: libs)
		XCTAssertTrue(try cat.children("Cmusic/artists", start: 0, count: 0).objects.map(\.title) == ["Složka"])

		do { let ok = await scanner.probePending(for: .seconds(30)) == false; XCTAssertTrue(ok) }
		XCTAssertTrue(try cat.children("Cmusic/artists", start: 0, count: 0).objects.map(\.title) == ["Kapela", "Složka"])
		let albums = try cat.children("Cmusic/albums", start: 0, count: 0).objects
		XCTAssertTrue(albums.map(\.title) == ["Album", "Deska"])
		let track = try XCTUnwrap(try cat.children(albums[0].id, start: 0, count: 0).objects.first)
		XCTAssertTrue(track.title.contains("Píseň") && track.artist == "Host" && (track.durationMs ?? 0) > 900)
		XCTAssertTrue(store.updateID() == 2)
	}

	func testPhotoRenditions() async throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		let src = dir.appending(path: "IMG_1.heic")
		try writeImage(src, type: "public.heic", width: 400, height: 300, orientation: 6)
		var o = CatalogObject(id: "I7", parentID: "D1", title: "IMG_1", isContainer: false)
		(o.path, o.format, o.size, o.width, o.height, o.orientation) = (src.path, MediaFormat.lookup("x.heic"), 1, 400, 300, 6)
		o.modified = Date()

		let thumbs = Thumbnails(dir: dir.appending(path: "cache"))
		for (size, w, h) in [("sm", 300, 400), ("tn", 120, 160)] {
			let got = await thumbs.get(o, RenditionSize.named(size)!)
			let url = try XCTUnwrap(got)
			let p = try XCTUnwrap(PhotoInfo.read(url.path))
			XCTAssertTrue(p.width == w && p.height == h && (p.orientation ?? 1) == 1)
			XCTAssertTrue(CGImageSourceGetType(CGImageSourceCreateWithURL(url as CFURL, nil)!) as String? == "public.jpeg")
		}
		let didl = DIDL.render([o], baseURL: "http://h")
		XCTAssertTrue(didl.contains(#">http://h/thumb/7/lrg.jpg</res><res protocolInfo="http-get:*:image/jpeg:DLNA.ORG_PN=JPEG_SM"#))
		XCTAssertTrue(!didl.contains("/media/"))
	}

	/// Folders without a picture of their own show what is inside, however deep.
	func testFolderCollage() async throws {
		let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		let root = dir.appending(path: "Fotky")
		for (folder, count) in [("Léto/Moře", 3), ("Léto/Hory", 2), ("Zima", 1)] {
			try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
			for n in 1...count {
				try writeImage(root.appending(path: "\(folder)/IMG_\(n).jpg"), type: "public.jpeg", width: 300, height: 200, orientation: 1)
			}
		}
		let lib = Library(name: "Fotky", paths: [root.path])
		let store = try Store(url: dir.appending(path: "index.sqlite"))
		let libs = try store.syncLibraries([lib]).map { IndexedLibrary(id: $0.value, library: lib) }
		LibraryScanner(store: store, libraries: libs) { _ in }.scanAll(force: true)
		let routes = Routes(config: ServerConfig(settings: Settings(name: "Test"), version: "test", iconURL: nil), store: store, libraries: libs)
		let router = routes.router()

		let folders = try routes.catalog.page("Cphotos/folders").entries
		XCTAssertEqual(folders.map(\.title), ["Léto", "Zima"])
		XCTAssertEqual(try folders.map { try routes.catalog.pictures($0.id).count }, [5, 1])
		for path in try folders.compactMap(\.artPath) + [XCTUnwrap(routes.catalog.page("0").entries.first?.artPath)] {
			let r = await call(router, .get, path)
			XCTAssertEqual(r.status, .ok)
			let image = try XCTUnwrap(CGImageSourceCreateWithData(r.body as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
			XCTAssertTrue(image.width == 160 && (106...107).contains(image.height))
		}
		XCTAssertEqual(FolderArt.id(String(FolderArt.path("Cmovies/g:Sci-Fi/žánr?").split(separator: "/")[1])), "Cmovies/g:Sci-Fi/žánr?")
		let missing = await call(router, .get, FolderArt.path("Cmovies/g:nic"))
		XCTAssertEqual(missing.status, .notFound)
	}
}

/// Tags replace the folder layout once probed; the untagged file keeps it.

private func writeImage(_ url: URL, type: String, width: Int, height: Int, orientation: Int) throws {
	let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
	                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
	let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
	CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
	XCTAssertTrue(CGImageDestinationFinalize(dest))
}

/// A rotated HEIC is served only as upright JPEG renditions, never upscaled.
