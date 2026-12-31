import Foundation
import MinorUpdater

/// Why an update failed, in Czech. MinorUpdater hands the reason over as an English text.
nonisolated enum UpdateFailure {
	private static let unverified = String(localized: "The downloaded update did not pass verification, so it was not installed.")
	private static let unusable = String(localized: "The release on the server cannot be used.")

	static func text(_ reason: String) -> String {
		/// What stands in `reason` in place of the sample value in the text of `error`.
		func value(_ error: UpdateError, _ sample: String) -> String? {
			let parts = error.localizedDescription.components(separatedBy: sample)
			guard parts.count == 2, reason.hasPrefix(parts[0]), reason.hasSuffix(parts[1]) else { return nil }
			return String(reason.dropFirst(parts[0].count).dropLast(parts[1].count))
		}
		if let status = value(.http(0), "0") { return String(localized: "The update server responded with HTTP \(status).") }
		if let message = value(.adminFailed("?"), "?") { return String(localized: "Could not install as administrator: \(message)") }
		if let path = value(.quarantineNotRemoved("?"), "?") {
			return String(localized: "The quarantine mark of the app could not be removed. Quit it, run in Terminal: xattr -dr com.apple.quarantine \(path) and open it again.")
		}
		if value(.signatureInvalid(0), "0") != nil || reason.hasPrefix("Refusing to download the update from ") { return unverified }
		if value(.assetMissing("?"), "?") != nil || value(.invalidRepository("?"), "?") != nil { return unusable }
		return switch reason {
		case "Updates are disabled for unsigned builds": String(localized: "Updates are disabled for unsigned builds.")
		case UpdateError.digestMismatch.localizedDescription, UpdateError.digestMissing.localizedDescription,
		     UpdateError.archiveInvalid.localizedDescription, UpdateError.bundleMismatch.localizedDescription: unverified
		case UpdateError.notNewer.localizedDescription: unusable
		case UpdateError.notWritable.localizedDescription: String(localized: "The app folder is not writable.")
		case UpdateError.adminCancelled.localizedDescription: String(localized: "The administrator password was not given.")
		case UpdateError.translocated.localizedDescription:
			String(localized: "The app runs from a temporary read-only copy and cannot update itself. Removing the quarantine mark of the app fixes it.")
		default: reason
		}
	}
}
