import CoreGraphics
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import XCTest
@testable import MinorDLNA

/// How far a TV got in a video it plays from its own menu, and the bar in its picture.
final class ProgressTests: XCTestCase {
	private struct Saved: Equatable { var position: Double, stopped: Bool }

	/// A film of an hour and 3600 MB, so a megabyte is a second.
	private final class Film: Sendable {
		let time = Mutex(0.0)
		let saved = Mutex<[Saved]>([])
		let video = PlaybackTracker.Video(client: "10.0.0.5", path: "/film.mkv", duration: 3600)
		static let mb = 1 << 20

		func tracker() -> PlaybackTracker {
			PlaybackTracker(now: { self.time.withLock { $0 } }, save: { _, _, position, stopped in
				self.saved.withLock { $0.append(Saved(position: position.rounded(), stopped: stopped)) }
			})
		}
		func stream(_ t: PlaybackTracker, from start: Double) -> any TransferObserver {
			t.begin(video, from: start, secondsPerByte: 1 / Double(Self.mb))
		}
		/// The TV plays for some seconds and takes a megabyte for each.
		func play(_ s: any TransferObserver, _ seconds: Int) {
			for _ in 0..<seconds {
				time.withLock { $0 += 1 }
				s.sent(Self.mb)
			}
		}
		var last: Saved? { saved.withLock { $0.last } }
	}

	func testStopAndSeek() {
		let film = Film(), t = film.tracker()
		let first = film.stream(t, from: 0)
		first.sent(90 * Film.mb) // fills the buffer at once
		film.play(first, 600)
		// Another connection that only reads the index at the end of the file.
		let index = film.stream(t, from: 3590)
		index.sent(Film.mb)
		index.ended()
		film.play(first, 10)
		first.ended()
		XCTAssertEqual(film.last, Saved(position: 610, stopped: true), "The time played, not what is downloaded")

		let second = film.stream(t, from: 2000)
		film.play(second, 20)
		second.ended()
		XCTAssertEqual(film.last, Saved(position: 2020, stopped: true))
	}

	func testPauseDoesNotRunOn() {
		let film = Film(), t = film.tracker()
		let first = film.stream(t, from: 0)
		first.sent(30 * Film.mb)
		film.play(first, 300)
		film.time.withLock { $0 += 7200 } // paused with 30 s in the buffer, then the connection is dropped
		first.ended()
		XCTAssertEqual(film.last, Saved(position: 330, stopped: true))
		// It goes on with what follows the buffer.
		let second = film.stream(t, from: 330)
		film.play(second, 100)
		second.ended()
		XCTAssertEqual(film.last?.position, 430)
	}

	func testLooksAndCopiesAreNotWatching() {
		let film = Film(), t = film.tracker()
		let look = film.stream(t, from: 0)
		film.play(look, 40)
		look.ended()
		let copy = film.stream(t, from: 0)
		for _ in 0..<90 {
			film.time.withLock { $0 += 1 }
			copy.sent(40 * Film.mb)
		}
		copy.ended()
		XCTAssertNil(film.saved.withLock { $0.first { $0.stopped } })
	}

	/// The server reports what a client took, also when it hangs up in the middle.
	func testServerFollowsTheTransfer() async throws {
		final class Seen: TransferObserver {
			let bytes = Mutex(0), ends = Mutex(0)
			func sent(_ n: Int) { bytes.withLock { $0 += n } }
			func ended() { ends.withLock { $0 += 1 } }
		}
		let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).bin")
		try Data(count: 64 << 20).write(to: file)
		defer { try? FileManager.default.removeItem(at: file) }
		let seen = Seen(), router = Router()
		router.get("/f") { _ in
			var r = HTTPResponse(status: .ok, body: .file(path: file.path, offset: 0, length: 64 << 20))
			r.transfer = seen
			return r
		}
		// macOS 26 may not say that the client has left, then the limit ends the transfer.
		let (port, stop) = try await serve(router, limits: .init(send: .seconds(4)))
		defer { stop() }
		let fd = connectLoopback(port, send: "GET /f HTTP/1.1\r\nHost: localhost\r\n\r\n")
		for _ in 0..<100 where seen.bytes.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(20)) }
		XCTAssertEqual(seen.ends.withLock { $0 }, 0)
		close(fd)
		let left = ContinuousClock.now
		while seen.ends.withLock({ $0 }) == 0, ContinuousClock.now - left < .seconds(15) { try await Task.sleep(for: .milliseconds(20)) }
		print("the transfer ended after", ContinuousClock.now - left)
		XCTAssertEqual(seen.ends.withLock { $0 }, 1)
		XCTAssertTrue((1..<(64 << 20)).contains(seen.bytes.withLock { $0 }))
	}

	func testTheBar() throws {
		var o = CatalogObject(id: "I7", parentID: "0", title: "Film", isContainer: false)
		o.format = MediaFormat.lookup("film.mkv")
		o.artItem = 7
		o.durationMs = 100_000
		XCTAssertNil(ProgressArt.path(o))
		XCTAssertTrue(DIDL.render([o], baseURL: "").contains("/thumb/7/tn.jpg"))
		o.positionMs = 50_000
		XCTAssertEqual(ProgressArt.path(o), "/progress/7/25.jpg")
		XCTAssertTrue(DIDL.render([o], baseURL: "").contains("/progress/7/25.jpg"))
		XCTAssertNil(ProgressArt.step("51.jpg"))

		let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).jpg")
		defer { try? FileManager.default.removeItem(at: url) }
		let ctx = try XCTUnwrap(CGContext(data: nil, width: 160, height: 90, bitsPerComponent: 8, bytesPerRow: 640, space: CGColorSpaceCreateDeviceRGB(),
		                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
		ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
		ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
		let out = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
		CGImageDestinationAddImage(out, try XCTUnwrap(ctx.makeImage()), nil)
		XCTAssertTrue(CGImageDestinationFinalize(out))
		let data = try XCTUnwrap(ProgressArt.draw(url, step: 25))
		let image = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
		ctx.draw(image, in: CGRect(x: 0, y: 0, width: 160, height: 90))
		let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
		func isRed(_ x: Int, _ y: Int) -> Bool { bytes[y * 640 + x * 4] > 180 && bytes[y * 640 + x * 4 + 2] < 90 }
		XCTAssertTrue(isRed(20, 87) && isRed(70, 87))
		XCTAssertFalse(isRed(100, 87) || isRed(20, 60))
	}
}
