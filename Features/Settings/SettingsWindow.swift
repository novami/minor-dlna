import AppKit
import SwiftUI

/// Settings window with the tabs in the toolbar, as AppKit draws them. (SwiftUI's own settings scene
/// highlights the tab buttons on hover.)
@MainActor
final class SettingsWindow: NSObject {
	static let shared = SettingsWindow()
	private var window: NSWindow?

	func show(model: AppModel) {
		if window == nil { window = makeWindow(model) }
		NSApp.activate()
		window?.makeKeyAndOrderFront(nil)
	}

	private func makeWindow(_ model: AppModel) -> NSWindow {
		let tabs = TitledTabs()
		tabs.tabStyle = .toolbar
		func add(_ title: String, _ symbol: String, _ content: some View) {
			let host = NSHostingController(rootView: SettingsPage { content }.environment(model))
			host.sizingOptions = .preferredContentSize
			let item = NSTabViewItem(viewController: host)
			item.label = title
			item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
			tabs.addTabViewItem(item)
		}
		add("Obecné", "gearshape", GeneralTab())
		add("Knihovny", "books.vertical", LibrariesTab())
		add("Metadata", "film", MetadataTab())
		add("Převod", "film.stack", TranscodeTab())
		add("Zařízení", "tv", DevicesTab())
		add("Úložiště", "internaldrive", StorageTab())
		add("Aktualizace", "arrow.triangle.2.circlepath", UpdatesTab())
		tabs.title = tabs.tabViewItems.first?.label
		let window = NSWindow(contentViewController: tabs)
		window.styleMask = [.titled, .closable]
		window.toolbarStyle = .preference
		window.isReleasedWhenClosed = false
		window.center()
		return window
	}
}

/// The window title follows the selected tab.
private final class TitledTabs: NSTabViewController {
	override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
		super.tabView(tabView, didSelect: item)
		if let item { title = item.label }
	}
}
