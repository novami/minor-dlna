import Foundation
import XCTest
@testable import MinorDLNA

final class LanguageTests: XCTestCase {
	private let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

	private func bundle(_ language: String) throws -> Bundle {
		try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)))
	}

	/// Texts without values, which are the keys as they stand in the code.
	func testEveryTextOfTheCodeHasACzechOne() throws {
		let czech = try bundle("cs")
		let localized = /(?:localized: |\b(?:Text|Button|Toggle|Label|Section|TextField|LabeledContent|ContentUnavailableView|help|navigationTitle)\()"([^"\\]*\p{L}{2}[^"\\]*)"/
		var missing: [String] = [], count = 0
		for folder in ["App", "Core", "Features"] {
			let files = try XCTUnwrap(FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: nil))
			for case let file as URL in files where file.pathExtension == "swift" {
				for match in try String(contentsOf: file, encoding: .utf8).matches(of: localized) where match.1 != "MinorDLNA" {
					count += 1
					if czech.localizedString(forKey: String(match.1), value: "?", table: nil) == "?" { missing.append(String(match.1)) }
				}
			}
		}
		XCTAssertGreaterThan(count, 150)
		XCTAssertEqual(missing, [])
	}

	func testEveryTextOfTheWebPageHasACzechOne() throws {
		let html = try String(contentsOf: root.appending(path: "Features/Web/index.html"), encoding: .utf8)
		let known = Set(html.matches(of: /(?m)^  '([^']+)': '/).map { String($0.1) })
		var used = html.matches(of: /\bt\('([^']+)'\)/).map { String($0.1) }
		let body = try XCTUnwrap(html.split(separator: "<body>").last?.split(separator: "<script>").first)
		used += body.matches(of: />\s*([^<>\s][^<>]*)</).map { $0.1.trimmingCharacters(in: .whitespacesAndNewlines) }
		used += body.matches(of: /(?:aria-label|placeholder)="([^"]+)"/).map { String($0.1) }
		XCTAssertEqual(Set(used).filter { $0.contains(/\p{L}{2}/) && $0 != "MinorDLNA" && !known.contains($0) }, [])
		XCTAssertTrue(WebPage.page(html, language: "cs").contains(#"<html lang="cs">"#))
	}

	func testCountsAreInTheRightForm() throws {
		XCTAssertEqual([1, 3, 5].map { String(localized: "\($0) items") }, ["1 položka", "3 položky", "5 položek"])
		let english = try bundle("en")
		XCTAssertEqual([1, 5].map { String(localized: "\($0) items", bundle: english) }, ["1 item", "5 items"])
	}

	func testSubtitlesPreferTheLanguageOfTheApp() {
		let files = ["Film.cs.srt", "Film.en.srt"]
		XCTAssertEqual(Scanner.name(files, "cs"), "Film.cs.srt")
		XCTAssertEqual(Scanner.name(files, "en"), "Film.en.srt")
	}

	func testMatchesAreLookedUpAgainInAnotherLanguage() throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		let store = try Store(url: dir.appending(path: "index.sqlite"))
		_ = try store.writer.run("INSERT INTO title_match (kind, query, status, checked_at) VALUES ('movies', 'Cosy Dens|1999', 1, 5)")
		func checked(_ language: String) throws -> Int64? {
			try MetadataService(store: store, dir: dir, client: WikidataClient(language: language)) {}.followLanguage()
			return try store.reader.one("SELECT checked_at FROM title_match") { $0.int64(0) }
		}
		XCTAssertEqual(try checked("cs"), 5)
		XCTAssertEqual(try checked("en"), 0)
		_ = try store.writer.run("UPDATE title_match SET checked_at = 5")
		XCTAssertEqual(try checked("en"), 5)
	}
}

private enum Scanner {
	static func name(_ files: [String], _ language: String) -> String? {
		LibraryScanner.matchSubtitle("/a/Film.mkv", files, language: language).map { ($0 as NSString).lastPathComponent }
	}
}
