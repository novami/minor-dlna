import AppKit

/// AppKit entry point for what SwiftUI does not cover: the app lives in the menu bar after its windows close.
final class AppDelegate: NSObject, NSApplicationDelegate {
	func applicationDidFinishLaunching(_ notification: Notification) {
		let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
		AppLog.app.info("Launched \(version, privacy: .public)")
		#if DEBUG
		DebugTools.runIfRequested()
		#endif
		let center = NotificationCenter.default
		center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
			MainActor.assumeIsolated { Self.updateDockPresence() }
		}
		center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
			// The closing window is still visible during the notification.
			DispatchQueue.main.async { Self.updateDockPresence() }
		}
	}

	/// The app is a menu bar agent, but it shows in the Dock (and Cmd-Tab) while the main window or Settings is open.
	@MainActor
	private static func updateDockPresence() {
		let hasWindow = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel) }
		let policy: NSApplication.ActivationPolicy = hasWindow ? .regular : .accessory
		if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
	}

	/// Stops the server before the app quits: SSDP says goodbye and conversions end.
	static var shutdown: (@Sendable () async -> Void)?

	/// The updater quits from a main actor task. AppKit then waits for the reply inside that task, so the main queue
	/// stands still: the shutdown must run off the main actor and the reply must come through the run loop.
	func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
		guard let shutdown = Self.shutdown else { return .terminateNow }
		Task.detached {
			await shutdown()
			RunLoop.main.perform(inModes: [.common, .modalPanel]) {
				MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
			}
			CFRunLoopWakeUp(CFRunLoopGetMain())
		}
		return .terminateLater
	}

	func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
		false
	}
}
