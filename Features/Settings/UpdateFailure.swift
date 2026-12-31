import Foundation
import MinorUpdater

/// Why an update failed, in Czech. MinorUpdater hands the reason over as an English text.
nonisolated enum UpdateFailure {
	private static let unverified = "Stažená aktualizace neprošla ověřením, proto se nenainstalovala."
	private static let unusable = "Vydání na serveru nejde použít."

	static func text(_ reason: String) -> String {
		/// What stands in `reason` in place of the sample value in the text of `error`.
		func value(_ error: UpdateError, _ sample: String) -> String? {
			let parts = error.localizedDescription.components(separatedBy: sample)
			guard parts.count == 2, reason.hasPrefix(parts[0]), reason.hasSuffix(parts[1]) else { return nil }
			return String(reason.dropFirst(parts[0].count).dropLast(parts[1].count))
		}
		if let status = value(.http(0), "0") { return "Server aktualizací odpověděl chybou HTTP \(status)." }
		if let message = value(.adminFailed("?"), "?") { return "Instalace s právy správce se nezdařila: \(message)" }
		if let path = value(.quarantineNotRemoved("?"), "?") {
			return "Karanténní značku aplikace se nepodařilo odstranit. Ukončete ji, v Terminálu spusťte xattr -dr com.apple.quarantine \(path) a znovu ji otevřete."
		}
		if value(.signatureInvalid(0), "0") != nil || reason.hasPrefix("Refusing to download the update from ") { return unverified }
		if value(.assetMissing("?"), "?") != nil || value(.invalidRepository("?"), "?") != nil { return unusable }
		return switch reason {
		case "Updates are disabled for unsigned builds": "Aktualizace jsou u nepodepsaných sestavení vypnuté."
		case UpdateError.digestMismatch.localizedDescription, UpdateError.digestMissing.localizedDescription,
		     UpdateError.archiveInvalid.localizedDescription, UpdateError.bundleMismatch.localizedDescription: unverified
		case UpdateError.notNewer.localizedDescription: unusable
		case UpdateError.notWritable.localizedDescription: "Do složky aplikace nejde zapisovat."
		case UpdateError.adminCancelled.localizedDescription: "Heslo správce nebylo zadáno."
		case UpdateError.translocated.localizedDescription:
			"Aplikace běží z dočasné kopie jen pro čtení a nemůže se sama aktualizovat. Pomůže odstranění karanténní značky aplikace."
		default: reason
		}
	}
}
