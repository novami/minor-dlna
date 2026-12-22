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
		_ = try DevTools.tool("ffprobe")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: samples.path), "no samples")
		let names = try FileManager.default.contentsOfDirectory(atPath: samples.path).filter { !["png", "srt"].contains(($0 as NSString).pathExtension) }.sorted()
		var checked = 0
		for name in names {
			let path = samples.appending(path: name).path
			guard let want = try? await DevTools.ffprobe(path) else { continue }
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
			// ffprobe only estimates the length of a raw AAC file from its size; the readers count the frames.
			if got.container != "aac" { XCTAssertEqual(Double(got.durationMs ?? 0), Double(want.durationMs ?? 0), accuracy: 100, name) }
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
				_ = CoverArt.picture(path: copy.path)
				if let r = try? MediaProbe.reader(path: copy.path) {
					_ = try? r.seek(to: 0.7)
					if let remux = try? FMP4Remuxer(source: r, minDuration: 0) { for _ in 0..<5 { _ = try? remux.next() } }
				}
			}
		}
	}

	/// Times and sizes from headers saturate instead of overflowing.
	func testNonsenseTimes() {
		XCTAssertEqual(MediaTime.rescale(-3003, from: 90_000, to: 1000), -33)
		XCTAssertEqual(MediaTime.rescale(1, from: 2, to: 1), 1)
		XCTAssertEqual(MediaTime.rescale(.max, from: 1, to: 90_000), MediaTime.limit)
		XCTAssertEqual(MediaTime.ticks(.nan, 1000), 0)
		XCTAssertEqual(MediaTime.ticks(-.infinity, 1000), -MediaTime.limit)
		XCTAssertEqual(MediaTime.steps(.max, 2), MediaTime.limit)
		let file = MediaFile(durationMs: -5, tracks: [MediaTrack(width: .max, height: 480, channels: 0, sampleRate: 48_000, timescale: 0)]).validated()
		XCTAssertNil(file.durationMs)
		XCTAssertEqual([file.tracks[0].width, file.tracks[0].height, file.tracks[0].channels, file.tracks[0].timescale], [nil, 480, nil, 1])
	}

	func testHDRFromBitstream() throws {
		let source = samples.appending(path: "hevc10_eac3_hdr.mkv")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		// The container states no colours; the stream's own usability information says PQ.
		XCTAssertEqual(HDR(try MediaProbe.probe(path: source.path)).transfer, "smpte2084")
		XCTAssertNil(HDR(try MediaProbe.probe(path: samples.appending(path: "h264_aac.mkv").path)).transfer)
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

	/// The segments of an HLS session play back to back, and the playlist lists all of them.
	func testNativeHLSSession() async throws {
		let source = samples.appending(path: "h264_aac.mkv")
		let ffmpeg = try DevTools.ffmpeg()
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let started = await NativeHLS.start(path: source.path, from: 0, hdr: HDR(), dir: dir) {}
		let worker = try XCTUnwrap(started)
		for _ in 0..<100 where worker.isRunning { try await Task.sleep(for: .milliseconds(100)) }
		XCTAssertFalse(worker.isRunning)
		let list = try String(contentsOf: dir.appending(path: "index.m3u8"), encoding: .utf8)
		XCTAssertTrue(list.contains("#EXT-X-ENDLIST") && list.contains("#EXT-X-MAP:URI=\"init.mp4\""))
		let names = list.split(separator: "\n").filter { $0.hasSuffix(".m4s") }.map(String.init)
		XCTAssertEqual(names.count, 5) // 20 s in segments of at least 4 s
		var all = try Data(contentsOf: dir.appending(path: "init.mp4"))
		for n in names { all.append(try Data(contentsOf: dir.appending(path: n))) }
		let whole = dir.appending(path: "all.mp4")
		try all.write(to: whole)
		XCTAssertEqual(try Self.decodeErrors(ffmpeg, whole.path), "")
		XCTAssertEqual(StreamInfo(init: try Data(contentsOf: dir.appending(path: "init.mp4"))).codecs.count, 2)
	}

	/// HEVC in MPEG-TS goes to fragmented MP4 for the browser: parameter sets move to hvcC and the result decodes cleanly.
	func testHEVCFromTransportStreamToFMP4() async throws {
		let ffmpeg = try DevTools.ffmpeg()
		let source = samples.appending(path: "hevc_aac.ts")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		let remux = try FMP4Remuxer(source: try MediaProbe.reader(path: source.path), minDuration: 0)
		var all = Data(remux.initSegment)
		while let chunk = try remux.next() { all.append(contentsOf: chunk.data) }
		let out = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).mp4")
		defer { try? FileManager.default.removeItem(at: out) }
		try all.write(to: out)
		XCTAssertEqual(try Self.decodeErrors(ffmpeg, out.path), "")
		let info = try MediaProbe.probe(path: out.path).probeInfo
		XCTAssertTrue(info.videoCodec == "hevc" && info.audioCodec == "aac" && info.width == 1920, "\(info)")

		// For a browser without HEVC the same file is converted to H.264.
		let converted = try XCTUnwrap(VideoConvertedSource(inner: try MediaProbe.reader(path: source.path), sdr: false))
		let h264 = try FMP4Remuxer(source: converted, minDuration: 0)
		var again = Data(h264.initSegment)
		while let chunk = try h264.next() { again.append(contentsOf: chunk.data) }
		try again.write(to: out)
		XCTAssertEqual(try Self.decodeErrors(ffmpeg, out.path), "")
		let second = try MediaProbe.probe(path: out.path).probeInfo
		XCTAssertTrue(second.videoCodec == "h264" && second.audioCodec == "aac", "\(second)")
	}

	/// Every sample file gives the bytes ffprobe finds in each of its streams, however its packets are cut.
	func testReadersFindAllMediaBytes() async throws {
		let ffprobe = try DevTools.tool("ffprobe")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: samples.path), "no samples")
		for name in ["h264_dts_51.ts", "h264_ac3.m2ts", "mpeg2_ac3.mpg", "mpeg1_mp2.mpg", "divx_ac3.avi", "h264_aac.mp4", "h264_aac_frag.mp4"] {
			let path = samples.appending(path: name).path
			let reader = try MediaProbe.reader(path: path)
			var mine: [Int: Int] = [:]
			while let p = try reader.next() { mine[p.track, default: 0] += p.data.count }
			let out = try await DevTools.run(ffprobe, ["-v", "error", "-show_entries", "packet=stream_index,size", "-of", "csv=p=0", path], timeout: 60)
			var theirs: [Int: Int] = [:]
			for line in String(decoding: out, as: UTF8.self).split(separator: "\n") {
				let f = line.split(separator: ",")
				if f.count == 2, let s = Int(f[0]), let n = Int(f[1]), s < reader.file.tracks.count { theirs[s, default: 0] += n }
			}
			XCTAssertEqual(mine, theirs, name)
		}
	}

	/// MPEG audio cut from a program stream gets steady times, so a player takes the remuxed file without complaints.
	func testProgramStreamToTransportStream() throws {
		let ffmpeg = try DevTools.ffmpeg()
		for name in ["mpeg1_mp2.mpg", "mpeg2_ac3.mpg"] {
			let source = samples.appending(path: name)
			try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
			let remux = try TSRemuxer(source: try MediaProbe.reader(path: source.path))
			var ts: [UInt8] = []
			while let chunk = try remux.next() { ts += chunk }
			let out = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).ts")
			defer { try? FileManager.default.removeItem(at: out) }
			try Data(ts).write(to: out)
			XCTAssertEqual(try Self.decodeErrors(ffmpeg, out.path), "", name)
		}
	}

	func testSeekInTransportStream() throws {
		let source = samples.appending(path: "h264_ac3.ts")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		let reader = try MediaProbe.reader(path: source.path)
		XCTAssertEqual(try reader.seek(to: 9.9), 8, accuracy: 0.05) // keyframes every two seconds
		var first: Packet?
		while let p = try reader.next(), first == nil || p.track == 0 && first?.track != 0 { first = first ?? p }
		XCTAssertNotNil(first)
	}

	/// What ffmpeg complains about when it decodes the whole file; empty when the file is sound.
	static func decodeErrors(_ ffmpeg: String, _ path: String) throws -> String {
		let p = Process()
		p.executableURL = URL(filePath: ffmpeg)
		p.arguments = ["-nostdin", "-v", "error", "-i", path, "-f", "null", "-"]
		let err = Pipe()
		p.standardError = err
		p.standardOutput = FileHandle.nullDevice
		try p.run()
		let data = err.fileHandleForReading.readDataToEndOfFile()
		p.waitUntilExit()
		return String(decoding: data, as: UTF8.self)
	}

	/// Audio converted by the system codecs plays: the result decodes without complaints and is stereo AAC.
	func testAACFromSurroundSound() throws {
		let ffmpeg = try DevTools.ffmpeg()
		let source = samples.appending(path: "h264_ac3_51.mkv")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		let converted = try XCTUnwrap(TranscodedSource(inner: try MediaProbe.reader(path: source.path), target: .aac))
		let remux = try TSRemuxer(source: converted)
		var ts: [UInt8] = []
		while let chunk = try remux.next() { ts += chunk }
		let out = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).ts")
		defer { try? FileManager.default.removeItem(at: out) }
		try Data(ts).write(to: out)
		XCTAssertEqual(try Self.decodeErrors(ffmpeg, out.path), "")
		let info = try MediaProbe.probe(path: out.path).probeInfo
		XCTAssertTrue(info.audioCodec == "aac" && info.channels == 2 && info.videoCodec == "h264")
		XCTAssertEqual(Double(info.durationMs ?? 0), 20000, accuracy: 150)
	}

	/// Vorbis from Matroska decodes with the app's own decoder: the left channel is the tone the file was made from.
	func testVorbisDecoder() throws {
		let source = samples.appending(path: "h264_vorbis.mkv")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		let reader = try MediaProbe.reader(path: source.path)
		let a = try XCTUnwrap(reader.file.firstAudio)
		let decoder = try XCTUnwrap(AudioToolboxCodec.anyDecoder(for: reader.file.tracks[a]))
		var pcm: [Float] = []
		while let p = try reader.next() { if p.track == a { pcm += try decoder.decode(p.data) } }
		XCTAssertEqual(decoder.channels, 2)
		XCTAssertGreaterThan(pcm.count, 800_000 * 2)
		for (channel, hz) in [(0, 440.0), (1, 660.0)] {
			var re = 0.0, im = 0.0
			for i in 0..<20_000 {
				let v = Double(pcm[(30_000 + i) * 2 + channel]), phase = 2 * Double.pi * hz * Double(i) / 44_100
				re += v * cos(phase)
				im += v * sin(phase)
			}
			XCTAssertEqual(2 * (re * re + im * im).squareRoot() / 20_000, 0.125, accuracy: 0.005, "channel \(channel)")
		}
	}

	/// The AC-3 encoder writes frames both ffmpeg and the system decoder take, with the level it was given.
	func testAC3EncoderFromSurroundSound() throws {
		let ffmpeg = try DevTools.ffmpeg()
		let source = samples.appending(path: "h264_eac3_51.mkv")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		let converted = try XCTUnwrap(TranscodedSource(inner: try MediaProbe.reader(path: source.path), target: .ac3))
		let remux = try TSRemuxer(source: converted)
		var ts: [UInt8] = []
		while let chunk = try remux.next() { ts += chunk }
		let out = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).ts")
		defer { try? FileManager.default.removeItem(at: out) }
		try Data(ts).write(to: out)
		XCTAssertEqual(try Self.decodeErrors(ffmpeg, out.path), "")
		let info = try MediaProbe.probe(path: out.path).probeInfo
		XCTAssertTrue(info.audioCodec == "ac3" && info.channels == 6)
		// The system decoder gives the 440 Hz tone, which sits in the centre channel, at its original level.
		let reader = try MediaProbe.reader(path: out.path)
		let a = try XCTUnwrap(reader.file.firstAudio)
		let decoder = try XCTUnwrap(AudioToolboxCodec.decoder(for: reader.file.tracks[a]))
		var pcm: [Float] = []
		while let p = try reader.next() { if p.track == a { pcm += try decoder.decode(p.data) } }
		let rms = (stride(from: 40_000 * 6 + 2, to: 60_000 * 6, by: 6).reduce(0.0) { $0 + Double(pcm[$1] * pcm[$1]) } / 20_000).squareRoot()
		XCTAssertEqual(rms, 0.0884, accuracy: 0.004)
	}

	/// The DTS decoder gives the same samples as the reference decoder, for stereo and for 5.1 with an LFE channel.
	func testDTSDecoder() async throws {
		let ffmpeg = try DevTools.ffmpeg()
		for name in ["dts_stereo.mkv", "dts_51_tones.mka", "h264_dts_51.ts"] {
			let path = samples.appending(path: name).path
			try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "no samples")
			XCTAssertTrue(DTSDecoder.decodes(path: path), name)
			let reader = try MediaProbe.reader(path: path)
			let a = try XCTUnwrap(reader.file.firstAudio)
			let decoder = try XCTUnwrap(DTSDecoder(track: reader.file.tracks[a]), name)
			var pcm: [Float] = []
			while let p = try reader.next() { if p.track == a { pcm += try decoder.decode(p.data) } }
			let wav = try await DevTools.run(ffmpeg, ["-v", "error", "-i", path, "-map", "0:a:0", "-c:a", "pcm_f32le", "-f", "wav", "-"])
			let at = try XCTUnwrap(wav.range(of: Data("data".utf8))).upperBound + 4
			let count = (wav.count - at) / 4
			let channels = decoder.channels
			XCTAssertGreaterThanOrEqual(pcm.count, count, name) // the reference leaves out the padding of the last frame
			let n = min(pcm.count, count)
			for ch in 0..<channels {
				var dot = 0.0, mine = 0.0, theirs = 0.0
				for i in stride(from: ch, to: n, by: channels) {
					let b = Double(wav.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at + i * 4, as: Float.self) }), x = Double(pcm[i])
					dot += x * b
					mine += x * x
					theirs += b * b
				}
				if theirs < 1e-9 { XCTAssertLessThan(mine, 1e-6, "\(name) channel \(ch)"); continue }
				XCTAssertEqual(dot / (mine * theirs).squareRoot(), 1, accuracy: 1e-6, "\(name) channel \(ch)")
				XCTAssertEqual((mine / theirs).squareRoot(), 1, accuracy: 0.001, "\(name) channel \(ch)")
			}
		}
	}

	/// DTS is converted to AC-3 for a TV that does not decode it: the result plays and has the six channels.
	func testDTSToAC3() throws {
		let ffmpeg = try DevTools.ffmpeg()
		let source = samples.appending(path: "h264_dts_51.ts")
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
		let converted = try XCTUnwrap(TranscodedSource(inner: try MediaProbe.reader(path: source.path), target: .ac3))
		let remux = try TSRemuxer(source: converted)
		var ts: [UInt8] = []
		while let chunk = try remux.next() { ts += chunk }
		let out = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).ts")
		defer { try? FileManager.default.removeItem(at: out) }
		try Data(ts).write(to: out)
		XCTAssertEqual(try Self.decodeErrors(ffmpeg, out.path), "")
		let info = try MediaProbe.probe(path: out.path).probeInfo
		XCTAssertTrue(info.audioCodec == "ac3" && info.channels == 6)
		XCTAssertEqual(Double(info.durationMs ?? 0), 20000, accuracy: 150)
	}

	/// The MPEG-4 Part 2 decoder gives the pictures of the reference decoder, with B pictures, quarter sample motion and four vectors.
	func testMPEG4Decoder() async throws {
		let ffmpeg = try DevTools.ffmpeg()
		for name in ["xvid_b.avi", "xvid_qb.avi", "xvid_mq.avi", "divx_ac3.avi"] {
			let path = samples.appending(path: name).path
			try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "no samples")
			XCTAssertTrue(OwnDecoders.supports(codec: "mpeg4", path: path), name)
			let reader = try MediaProbe.reader(path: path)
			let v = try XCTUnwrap(reader.file.firstVideo)
			let track = reader.file.tracks[v]
			let (w, h) = (try XCTUnwrap(track.width), try XCTUnwrap(track.height))
			let decoder = MPEG4Decoder()
			var pictures: [MPEG4Picture] = []
			while let p = try reader.next() {
				guard p.track == v else { continue }
				pictures += try decoder.decode(p.data)
				if pictures.count >= 60 { break } // enough to cover the picture types, the 1080p sample is slow to decode
			}
			let reference = try await DevTools.run(ffmpeg, ["-v", "error", "-i", path, "-map", "0:v:0", "-frames:v", "60", "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], timeout: 120)
			let frameSize = w * h * 3 / 2
			XCTAssertGreaterThanOrEqual(pictures.count, min(60, reference.count / frameSize) - 2, name)
			for (n, picture) in pictures.prefix(reference.count / frameSize).enumerated() {
				var squares = 0.0
				for r in 0..<h {
					for c in 0..<w {
						let d = Double(Int(picture.y[r * picture.width + c]) - Int(reference[n * frameSize + r * w + c]))
						squares += d * d
					}
				}
				let psnr = squares == 0 ? 99 : 10 * log10(255 * 255 / (squares / Double(w * h)))
				XCTAssertGreaterThan(psnr, 40, "\(name) picture \(n)")
			}
		}
	}

	/// A transport stream states no VC-1 picture size, it comes from the sequence header in the stream.
	func testVC1SequenceHeader() throws {
		let source = samples.appending(path: "vc1_interlaced.mkv").path
		try XCTSkipUnless(FileManager.default.fileExists(atPath: source), "no samples")
		let file = try MediaProbe.reader(path: source).file
		let track = file.tracks[try XCTUnwrap(file.firstVideo)]
		// The headers as a stream starts with them, followed by a frame.
		let stream = [UInt8](track.codecPrivate).drop { $0 != 0 } + [0, 0, 1, 0x0D, 0x80]
		let header = try XCTUnwrap(VC1Decoder.sequenceHeader(in: Array(stream)))
		XCTAssertEqual(header.width, 1920)
		XCTAssertEqual(header.height, 1080)
		XCTAssertFalse(header.units.suffix(5).starts(with: [0, 0, 1, 0x0D]))
	}

	/// The app's VC-1 decoder gives exactly the pictures of ffmpeg: simple and main profile with B pictures, and the advanced profile, progressive and interlaced, frames and field pictures.
	func testVC1Decoder() async throws {
		let ffmpeg = try DevTools.ffmpeg()
		for name in ["wmv3_main.mkv", "wmv3_main_b.mkv", "vc1_adv_b.mkv", "vc1_interlaced.mkv", "vc1_field.mkv", "vc1_field_b.mkv"] {
			let path = samples.appending(path: name).path
			try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "no samples")
			XCTAssertTrue(OwnDecoders.supports(codec: "vc1", path: path), name)
			let reader = try MediaProbe.reader(path: path)
			let v = try XCTUnwrap(reader.file.firstVideo)
			let track = reader.file.tracks[v]
			let (w, h) = (try XCTUnwrap(track.width), try XCTUnwrap(track.height))
			let decoder = VC1Decoder()
			try decoder.configure(codecPrivate: [UInt8](track.codecPrivate), width: w, height: h)
			// The debug build decodes large pictures slowly, fewer of them are compared.
			// The B fields of the last sample start at its picture 30, most pictures before are skipped ones.
			let count = name == "vc1_field_b.mkv" ? 34 : (w > 1000 ? 12 : 40)
			var pictures: [VC1Frame] = []
			while pictures.count < count, let p = try reader.next() {
				guard p.track == v else { continue }
				pictures += try decoder.decode([UInt8](p.data))
			}
			let reference = try await DevTools.run(ffmpeg, ["-v", "error", "-i", path, "-map", "0:v:0", "-frames:v", "\(count)", "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"], timeout: 120)
			let frameSize = w * h * 3 / 2
			XCTAssertGreaterThanOrEqual(pictures.count, min(count, reference.count / frameSize) - 2, name)
			for (n, f) in pictures.prefix(reference.count / frameSize).enumerated() {
				var same = true
				for r in 0..<h { same = same && f.y[(r * f.yStride)..<(r * f.yStride + w)].elementsEqual(reference[(n * frameSize + r * w)..<(n * frameSize + r * w + w)]) }
				for r in 0..<(h / 2) {
					let o = n * frameSize + w * h + r * (w / 2)
					same = same && f.u[(r * f.cStride)..<(r * f.cStride + w / 2)].elementsEqual(reference[o..<(o + w / 2)])
					same = same && f.v[(r * f.cStride)..<(r * f.cStride + w / 2)].elementsEqual(reference[(o + w * h / 4)..<(o + w * h / 4 + w / 2)])
				}
				XCTAssertTrue(same, "\(name) picture \(n)")
			}
		}
	}

	/// What the FLAC encoder writes ffmpeg decodes to exactly the samples that went in, for mono and 5.1, and the app's decoder agrees.
	func testFlacRoundTrip() async throws {
		let ffmpeg = try DevTools.ffmpeg()
		try XCTSkipUnless(FileManager.default.fileExists(atPath: samples.path), "no samples")
		for name in ["plain.wav", "h264_ac3_51.mkv"] {
			let reader = try MediaProbe.reader(path: samples.appending(path: name).path)
			let a = try XCTUnwrap(reader.file.firstAudio)
			let decoder = try XCTUnwrap(AudioToolboxCodec.anyDecoder(for: reader.file.tracks[a]))
			var pcm: [Float] = []
			while let p = try reader.next() { if p.track == a { pcm += try decoder.decode(p.data) } }
			let encoder = try XCTUnwrap(FlacEncoder(sampleRate: Int(decoder.sampleRate), channels: decoder.channels, bitsPerSample: 16))
			var file = encoder.header
			for f in encoder.encode(pcm, flush: true) { file += f }
			let url = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).flac")
			defer { try? FileManager.default.removeItem(at: url) }
			try Data(file).write(to: url)
			let wanted = Data(pcm.flatMap { v -> [UInt8] in
				let q = Int16(max(min((v * 32768).rounded(), 32767), -32768))
				return [UInt8(truncatingIfNeeded: q), UInt8(truncatingIfNeeded: q >> 8)]
			})
			let wav = try await DevTools.run(ffmpeg, ["-v", "error", "-i", url.path, "-c:a", "pcm_s16le", "-f", "wav", "-"], timeout: 60)
			// The samples start after the "data" chunk header.
			let marker = try XCTUnwrap(wav.range(of: Data("data".utf8)))
			XCTAssertEqual(wav.suffix(from: marker.upperBound + 4), wanted, name)
			// The app reads its own file back.
			let back = try MediaProbe.reader(path: url.path)
			let again = try XCTUnwrap(AudioToolboxCodec.anyDecoder(for: back.file.tracks[0]))
			var count = 0
			while let p = try back.next() { count += try again.decode(p.data).count }
			XCTAssertEqual(count, pcm.count, name)
		}
	}

	/// Video converted by VideoToolbox plays: H.264 in 1080p at most, also from HDR and from sources with reordered pictures.
	func testVideoConversion() throws {
		let ffmpeg = try DevTools.ffmpeg()
		for (name, sdr, frames, size) in [("h264_aac.mkv", false, 500, 1920), ("hevc10_eac3_hdr.mkv", true, 500, 1920), ("mpeg2_ac3.mpg", false, 500, 1920),
		                                  ("xvid_qb.avi", false, 100, 640), ("vp9_opus.webm", false, 500, 1920), ("wmv3_main.mkv", false, 100, 640)] {
			let source = samples.appending(path: name)
			try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path), "no samples")
			var reader = try MediaProbe.reader(path: source.path)
			if name.contains("opus") { reader = try XCTUnwrap(TranscodedSource(inner: reader, target: .aac), name) } // TS cannot carry Opus
			let converted = try XCTUnwrap(VideoConvertedSource(inner: reader, sdr: sdr), name)
			let remux = try TSRemuxer(source: converted)
			var ts: [UInt8] = []
			while let chunk = try remux.next() { ts += chunk }
			let out = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID()).ts")
			defer { try? FileManager.default.removeItem(at: out) }
			try Data(ts).write(to: out)
			XCTAssertEqual(try Self.decodeErrors(ffmpeg, out.path), "", name)
			let info = try MediaProbe.probe(path: out.path).probeInfo
			XCTAssertTrue(info.videoCodec == "h264" && info.width == size && info.pixFmt == "yuv420p", name)
			// Every picture is there once.
			var starts = 0
			for i in stride(from: 0, to: ts.count, by: 188) where ts[i + 1] & 0x40 != 0 && (Int(ts[i + 1] & 0x1F) << 8 | Int(ts[i + 2])) == 0x100 { starts += 1 }
			XCTAssertEqual(starts, frames, name)
		}
	}

	/// Thumbnails come from the app's own decoding and cover extraction.
	func testPicturesFromVideoAndCovers() throws {
		try XCTSkipUnless(FileManager.default.fileExists(atPath: samples.path), "no samples")
		for (name, width) in [("h264_aac.mkv", 1920), ("mpeg2_ac3.mpg", 1920), ("h264_ac3.ts", 1920), ("hevc_eac3_51.ts", 1920), ("mpeg2_mp2.ts", 1920), ("h264_ac3.m2ts", 1920),
			("divx_ac3.avi", 1920), ("wmv3_main.mkv", 640), ("vc1_adv_b.mkv", 1440), ("vp9_opus.webm", 1920), ("hevc_4k.mkv", 3840), ("hevc10_eac3_hdr.mkv", 1920)] {
			let image = try XCTUnwrap(FrameGrabber.picture(path: samples.appending(path: name).path, at: 5), name)
			XCTAssertEqual(image.width, width, name)
		}
		for name in ["tagged.mp3", "tagged.m4a", "tagged.flac"] {
			let bytes = try XCTUnwrap(CoverArt.picture(path: samples.appending(path: name).path), name)
			// The cover is a PNG or a JPEG.
			XCTAssertTrue(bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) || bytes.starts(with: [0xFF, 0xD8]), name)
		}
		XCTAssertNil(CoverArt.picture(path: samples.appending(path: "plain.wav").path))
	}
}
