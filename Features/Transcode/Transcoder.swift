import Foundation
import Synchronization

/// Converted media for TVs and browsers: it hands out the slots for concurrent conversions and lists what is running.
nonisolated final class Transcoder: Sendable {
	private let maxSessions: Int
	private let active = Mutex(0)
	private let sessions = Mutex<[UUID: TranscodeSession]>([:])

	init(maxSessions: Int) {
		self.maxSessions = max(maxSessions, 1)
	}

	/// A held transcoding slot, released when the response body that owns it goes away.
	final class Lease: Sendable {
		private let release: @Sendable () -> Void
		private let awake = SleepGuard.shared.hold()
		init(_ release: @escaping @Sendable () -> Void) { self.release = release }
		deinit { release() }
	}

	/// Takes a slot; a player often reconnects at once, so the previous conversion gets a moment to end.
	func acquire() async -> Lease? {
		for _ in 0..<50 {
			let got = active.withLock { n in
				guard n < maxSessions else { return false }
				n += 1
				return true
			}
			if got {
				return Lease { self.active.withLock { $0 -= 1 } }
			}
			try? await Task.sleep(for: .milliseconds(100))
		}
		return nil
	}

	var running: Int { active.withLock { $0 } }

	/// Shows a conversion that does not stream through stream(_:) in the overview.
	func track(_ s: TranscodeSession) { sessions.withLock { $0[s.id] = s } }
	func untrack(_ id: UUID) { sessions.withLock { $0[id] = nil } }

	var current: [TranscodeSession] { sessions.withLock { $0.values.sorted { $0.began < $1.began } } }

	/// The keyframe at or before t. A copied stream starts there; the other one is cut to match.
	func keyframe(_ path: String, before t: Double) async -> Double {
		guard t > 0 else { return 0 }
		return await NativeRemux.keyframe(path: path, before: t) ?? t
	}

	/// The latest start in seconds a client may ask for.
	static let maxStart = 1e6

	/// Start of "npt=123.4-", "npt=0:02:03.5-" or "npt=10-20" in seconds.
	static func parseNPT(_ header: String) -> Double? {
		let h = header.trimmingCharacters(in: .whitespaces)
		guard h.hasPrefix("npt=") else { return nil }
		let from = h.dropFirst(4).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
		if from.isEmpty || from == "now" { return 0 }
		let parts = from.split(separator: ":", omittingEmptySubsequences: false)
		guard parts.count <= 3 else { return nil }
		var secs = 0.0
		for part in parts {
			guard let v = Double(part), v >= 0 else { return nil }
			secs = secs * 60 + v
		}
		return secs <= maxStart ? secs : nil
	}
}
