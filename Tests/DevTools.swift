import Foundation
import XCTest
@testable import MinorDLNA

/// A development ffmpeg and ffprobe (Homebrew or MINORDLNA_FFMPEG) used only to make test media and to check the app's output.
/// The app itself does not use them; tests that need them are skipped where they are missing.
enum DevTools {
	static func tool(_ name: String) throws -> String {
		var dirs = ["/opt/homebrew/bin", "/usr/local/bin"]
		if let own = ProcessInfo.processInfo.environment["MINORDLNA_FFMPEG"] { dirs.insert((own as NSString).deletingLastPathComponent, at: 0) }
		for d in dirs where FileManager.default.isExecutableFile(atPath: "\(d)/\(name)") { return "\(d)/\(name)" }
		throw XCTSkip("\(name) not found: brew install ffmpeg (development only)")
	}

	static func ffmpeg() throws -> String { try tool("ffmpeg") }

	static func run(_ exe: String, _ args: [String], timeout: TimeInterval = 60) async throws -> Data {
		try await Task.detached {
			let p = Process()
			p.executableURL = URL(filePath: exe)
			p.arguments = (exe.hasSuffix("ffmpeg") ? ["-nostdin"] : []) + args
			let out = Pipe()
			p.standardOutput = out
			p.standardError = FileHandle.nullDevice
			try p.run()
			let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
			DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
			let data = out.fileHandleForReading.readDataToEndOfFile()
			p.waitUntilExit()
			killer.cancel()
			guard p.terminationStatus == 0 else { throw NSError(domain: "DevTools", code: Int(p.terminationStatus)) }
			return data
		}.value
	}

	/// What ffprobe reports about a file, in the fields the app's own probe fills.
	static func ffprobe(_ path: String) async throws -> ProbeInfo {
		let data = try await run(try tool("ffprobe"), ["-v", "error", "-print_format", "json", "-show_format", "-show_streams", path])
		let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
		let streams = json["streams"] as? [[String: Any]] ?? []
		let format = json["format"] as? [String: Any] ?? [:]
		var info = ProbeInfo()
		info.container = format["format_name"] as? String
		info.durationMs = (format["duration"] as? String).flatMap(Double.init).map { Int(($0 * 1000).rounded()) }
		for s in streams {
			let attached = (s["disposition"] as? [String: Any])?["attached_pic"] as? Int == 1
			switch s["codec_type"] as? String {
			case "video" where attached: info.hasPicture = true
			case "video" where info.videoCodec == nil:
				info.videoCodec = s["codec_name"] as? String
				info.width = s["width"] as? Int
				info.height = s["height"] as? Int
				info.pixFmt = s["pix_fmt"] as? String
			case "audio" where info.audioCodec == nil:
				info.audioCodec = s["codec_name"] as? String
				info.channels = s["channels"] as? Int
			default: break
			}
		}
		return info
	}
}
