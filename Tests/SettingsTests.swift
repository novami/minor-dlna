import Foundation
import MinorUpdater
import XCTest
@testable import MinorDLNA

final class SettingsTests: XCTestCase {
	func testRoundTrip() throws {
		let url = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())/settings.json")
		defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
		var s = Settings(name: "Obývák", port: 8300)
		s.libraries = [Library(name: "Filmy", paths: ["/Volumes/Data/Filmy"])]
		try SettingsStore.save(s, to: url)
		XCTAssertTrue(try SettingsStore.load(from: url) == s)
	}

	func testMissingKeysGetDefaults() throws {
		let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"name":"TV","port":9000}"#.utf8))
		XCTAssertTrue(s.name == "TV")
		XCTAssertTrue(s.port == 9000)
		XCTAssertTrue(s.libraries.isEmpty)
		XCTAssertTrue(!s.autoNextEpisode)
	}

	func testOutOfRangeValuesFallBack() throws {
		let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"port":0,"transcode":{"maxSessions":500}}"#.utf8))
		XCTAssertEqual(s.port, 8200)
		XCTAssertEqual(s.transcode.maxSessions, TranscodeSettings.sessionRange.upperBound)
	}

	func testMissingFileGivesDefaults() throws {
		let s = try SettingsStore.load(from: URL(filePath: "/nonexistent/settings.json"))
		XCTAssertTrue(s.port == 8200)
	}

	func testPasswordHashStaysOutOfTheFile() throws {
		let written = String(decoding: try JSONEncoder().encode(RemoteSettings(enabled: true, passwordHash: "pbkdf2-sha256$1$a$b")), as: UTF8.self)
		XCTAssertFalse(written.contains("pbkdf2"))
		XCTAssertTrue(written.contains("enabled"))
	}

	func testReasonsOfFailedUpdatesAreInCzech() {
		XCTAssertEqual(UpdateFailure.text(UpdateError.http(503).localizedDescription), "Server aktualizací odpověděl chybou HTTP 503.")
		XCTAssertEqual(UpdateFailure.text(UpdateError.digestMismatch.localizedDescription), "Stažená aktualizace neprošla ověřením, proto se nenainstalovala.")
		XCTAssertTrue(UpdateFailure.text(UpdateError.quarantineNotRemoved("/A b.app").localizedDescription).contains("com.apple.quarantine /A b.app a znovu"))
		XCTAssertEqual(UpdateFailure.text("Jiná chyba"), "Jiná chyba")
	}
}
