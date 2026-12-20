import Foundation
import XCTest
@testable import MinorDLNA

final class ContainerTests: XCTestCase {
	private let samples = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "build/samples")

	func testBitsAndGenres() {
		var r = BitReader(raw: [0b1010_0110, 0b0100_0000])
		XCTAssertEqual(r.ue(), 0) // 1
		XCTAssertEqual(r.ue(), 1) // 010
		XCTAssertEqual(r.ue(), 2) // 011
		XCTAssertEqual(r.se(), 2) // 00100 is ue 3
		XCTAssertEqual(ID3.genre("(8)"), "Jazz")
		XCTAssertEqual(ID3.genre("17"), "Rock")
		XCTAssertEqual(ID3.genre("Folk"), "Folk")
		let h = EBML.header([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x00])
		XCTAssertTrue(h?.id == 0x1A45DFA3 && h?.size == 31 && h?.length == 5)
	}

	/// The readers agree with ffprobe on the generated samples (Scripts/make-samples.sh).
	func testSamplesMatchFFprobe() async throws {
		let prober = Prober()
		try XCTSkipUnless(prober.available && FileManager.default.fileExists(atPath: samples.path), "no ffprobe or samples")
		let names = try FileManager.default.contentsOfDirectory(atPath: samples.path).filter { !["png", "srt"].contains(($0 as NSString).pathExtension) }.sorted()
		var checked = 0
		for name in names {
			let path = samples.appending(path: name).path
			guard let want = try? await prober.probeWithFFprobe(path) else { continue }
			let got = try MediaProbe.probe(path: path).probeInfo
			let first: (String?) -> String? = { $0?.split(separator: ",").first.map(String.init) }
			XCTAssertEqual(first(got.container), first(want.container), name)
			XCTAssertEqual(got.videoCodec, want.videoCodec, name)
			XCTAssertEqual(got.audioCodec, want.audioCodec, name)
			XCTAssertEqual(got.width, want.width, name)
			XCTAssertEqual(got.height, want.height, name)
			XCTAssertEqual(got.channels, want.channels, name)
			XCTAssertEqual(got.hasPicture, want.hasPicture, name)
			XCTAssertEqual(got.pixFmt?.replacingOccurrences(of: "yuvj", with: "yuv"), want.pixFmt?.replacingOccurrences(of: "yuvj", with: "yuv"), name)
			XCTAssertEqual(Double(got.durationMs ?? 0), Double(want.durationMs ?? 0), accuracy: 100, name)
			checked += 1
		}
		XCTAssertGreaterThan(checked, 10)
	}

	/// Damaged files fail or give partial information, never trap.
	func testDamagedFilesAreSurvived() throws {
		try XCTSkipUnless(FileManager.default.fileExists(atPath: samples.path), "no samples")
		var seed: UInt64 = 42
		func next() -> Int {
			seed = seed &* 6364136223846793005 &+ 1442695040888963407
			return Int(seed >> 33)
		}
		let tmp = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tmp) }
		for name in try FileManager.default.contentsOfDirectory(atPath: samples.path) where !["png", "srt"].contains((name as NSString).pathExtension) {
			guard let handle = try? FileHandle(forReadingFrom: samples.appending(path: name)), var data = try handle.read(upToCount: 2 << 20), !data.isEmpty else { continue }
			defer { try? handle.close() }
			for round in 0..<4 {
				for _ in 0..<(round * 20 + 3) { data[next() % min(data.count, 4000)] = UInt8(truncatingIfNeeded: next()) }
				let copy = tmp.appending(path: name)
				try (round == 3 ? Data(data.prefix(next() % data.count)) : data).write(to: copy)
				_ = try? MediaProbe.probe(path: copy.path)
			}
		}
	}
}
