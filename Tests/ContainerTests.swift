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

	func testDecodeTimesOfBFrames() {
		// Decode order I0 P3 B1 B2 P6 B4 B5 in 40 ms frames: the decode times rise by a frame and never pass the presentation times.
		var dt = DecodeTimes<Int>()
		let pts: [Int64] = [0, 3, 1, 2, 6, 4, 5].map { $0 * 3600 }
		var out: [(Int, Int64, Int64)] = []
		for (i, t) in pts.enumerated() { out += dt.add(i, pts: t) }
		out += dt.finish()
		XCTAssertEqual(out.map(\.0), Array(0..<7))
		XCTAssertTrue(zip(out, out.dropFirst()).allSatisfy { $0.2 < $1.2 })
		XCTAssertTrue(out.allSatisfy { $0.2 <= $0.1 })
		XCTAssertEqual(out.map(\.1), pts)
	}

	/// Remuxed to MPEG-TS, every packet of the source comes out once, and the result reads back with the same streams.
	func testRemuxToTransportStream() throws {
		let source = samples.appending(path: "h264_ac3_51.mkv")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		let reader = try MediaProbe.reader(path: source.path)
		var counts: [Int: Int] = [:]
		while let p = try reader.next() { counts[p.track, default: 0] += 1 }
		let remux = try TSRemuxer(source: try MediaProbe.reader(path: source.path))
		var ts: [UInt8] = []
		while let chunk = try remux.next() { ts += chunk }
		XCTAssertEqual(ts.count % 188, 0)
		var starts: [Int: Int] = [:]
		for i in stride(from: 0, to: ts.count, by: 188) where ts[i + 1] & 0x40 != 0 {
			starts[Int(ts[i + 1] & 0x1F) << 8 | Int(ts[i + 2]), default: 0] += 1
		}
		XCTAssertEqual(starts[0x100], counts[0])
		XCTAssertEqual(starts[0x101], counts[1])
		let out = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).ts")
		defer { try? FileManager.default.removeItem(at: out) }
		try Data(ts).write(to: out)
		let info = try MediaProbe.probe(path: out.path).probeInfo
		XCTAssertTrue(info.container == "mpegts" && info.videoCodec == "h264" && info.audioCodec == "ac3" && info.channels == 6 && info.height == 1080)
		XCTAssertEqual(Double(info.durationMs ?? 0), 20000, accuracy: 100)
	}

	func testMP4PacketsMatchMatroska() throws {
		let mp4 = samples.appending(path: "h264_aac.mp4"), mkv = samples.appending(path: "h264_aac.mkv")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: mp4.path), "no samples")
		func sizes(_ path: String) throws -> [Int: [Int]] {
			let r = try MediaProbe.reader(path: path)
			var out: [Int: [Int]] = [:]
			while let p = try r.next() { out[p.track, default: []].append(p.data.count) }
			return out
		}
		let a = try sizes(mp4.path), b = try sizes(mkv.path)
		XCTAssertEqual(a[0], b[0]) // the same video in both
		XCTAssertEqual(a[1]?.count, b[1]?.count)
		let r = try MediaProbe.reader(path: mp4.path)
		XCTAssertEqual(try r.seek(to: 7.9), 6, accuracy: 0.1) // keyframes every two seconds from 0, the first audio shift apart
	}
}
