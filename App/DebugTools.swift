#if DEBUG
import AppKit

/// Debug builds only, for checking the UI from a script without screen control:
/// `--debug-open settings|about` opens the window, `--snapshot <png>` saves the main window and every other
/// visible window or sheet as `<png without .png>-2.png`, `--snapshot-delay <s>` waits (default 1.5 s),
/// `--quit-after-debug` quits afterwards. `-AppleLanguages '(en)'` forces a language.
enum DebugTools {
	private static func value(_ flag: String) -> String? {
		let args = ProcessInfo.processInfo.arguments
		return args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
	}

	/// Set by the App before launch finishes.
	@MainActor static var model: AppModel?

	@MainActor
	static func runIfRequested() {
		let args = ProcessInfo.processInfo.arguments
		let snapshot = value("--snapshot")
		let open = value("--debug-open")
		guard snapshot != nil || open != nil else { return }
		Task { @MainActor in
			try? await Task.sleep(for: .seconds(0.8))
			if open == "settings", let model { SettingsWindow.shared.show(model: model) }
			if open == "about" { AboutPanel.show() }
			try? await Task.sleep(for: .seconds(value("--snapshot-delay").flatMap(Double.init) ?? 1.5))
			if let snapshot { writeSnapshots(to: snapshot) }
			if args.contains("--quit-after-debug") { NSApp.terminate(nil) }
		}
	}

	@MainActor
	private static func writeSnapshots(to path: String) {
		let windows = NSApp.windows.filter { $0.isVisible && $0.contentView != nil && $0.frame.width > 100 && (!($0 is NSPanel) || value("--debug-open") == "about") }
			.sorted { $0.isMainWindow && !$1.isMainWindow }
		for (i, window) in windows.enumerated() {
			let target = i == 0 ? path : path.replacingOccurrences(of: ".png", with: "-\(i + 1).png")
			guard let view = window.contentView?.superview ?? window.contentView,
				let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
			view.cacheDisplay(in: view.bounds, to: rep)
			try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: target))
		}
	}
}
#endif
