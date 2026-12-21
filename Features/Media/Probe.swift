import Foundation
import Synchronization

/// Technical details and tags of a video or audio file.
nonisolated struct ProbeInfo: Sendable, Equatable {
	var durationMs: Int?
	var bitrate: Int?
	var container: String?
	var videoCodec: String?
	var width: Int?
	var height: Int?
	var pixFmt: String?
	var audioCodec: String?
	var channels: Int?
	var hasPicture = false
	/// Container tags with lowercased keys.
	var tags: [String: String] = [:]

	func tag(_ keys: String...) -> String? {
		for k in keys {
			if let v = tags[k]?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return v }
		}
		return nil
	}

	/// Leading number of "3", "03/12" or "2019-05-01".
	static func number(_ s: String?) -> Int? {
		guard let s, let n = Int(s.prefix(while: \.isNumber)), n > 0 else { return nil }
		return n
	}
}

/// Reads the technical details and tags of a file with the app's own container readers.
nonisolated struct Prober: Sendable {
	struct Failed: Error, CustomStringConvertible {
		let description: String
	}

	/// The readers are part of the app.
	var available: Bool { true }

	/// A file that does not answer in time (a stalled network volume) fails.
	func probe(_ path: String, timeout: TimeInterval = 30) async throws -> ProbeInfo {
		let result: Result<ProbeInfo, Failed> = await withCheckedContinuation { cont in
			let done = Mutex(false)
			let finish: @Sendable (Result<ProbeInfo, Failed>) -> Void = { r in
				if done.withLock({ was in defer { was = true }; return !was }) { cont.resume(returning: r) }
			}
			DispatchQueue.global(qos: .utility).async {
				do { finish(.success(try MediaProbe.probe(path: path).probeInfo)) } catch { finish(.failure(Failed(description: "\(error)"))) }
			}
			DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(.failure(Failed(description: "the file did not answer in \(Int(timeout)) s"))) }
		}
		return try result.get()
	}
}
