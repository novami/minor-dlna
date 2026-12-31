import AppKit
import MinorUpdater
import SwiftUI

@main
struct MinorDLNAApp: App {
	@NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
	@State private var model: AppModel

	init() {
		// AppKit would otherwise open launch arguments as files and alert that they cannot be opened.
		UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
		let model = AppModel()
		_model = State(initialValue: model)
		// Not from the window: the app is a menu bar agent and the window may never open.
		model.updater.presentNotices(labels: UpdateNoticeLabels(
			installedTitle: String(localized: "The app was updated"),
			installedText: { String(localized: "MinorDLNA was updated from version \($0) to \($1).") },
			failedTitle: String(localized: "The update failed"),
			failedText: { version, reason in
				reason.map { String(localized: "Version \(version) could not be installed. \(UpdateFailure.text($0))") }
					?? String(localized: "Version \(version) was not installed, the previous one still runs.")
			},
			whatsNew: String(localized: "What’s New"),
			releasePage: String(localized: "Open Release Page")
		))
		model.updater.startAutomaticChecks()
		#if DEBUG
		DebugTools.model = model
		#endif
	}

	var body: some Scene {
		MenuBarExtra {
			MenuContent().environment(model)
		} label: {
			if model.updater.waiting?.isOverdue == true {
				Image(nsImage: MenuBarIcon.withDot).accessibilityLabel("MinorDLNA, an update is waiting")
			} else {
				Label("MinorDLNA", systemImage: "play.tv")
			}
		}
		Window("MinorDLNA", id: "main") {
			MainView().environment(model)
		}
		.defaultSize(width: 860, height: 640)
		.commands {
			CommandGroup(replacing: .appInfo) {
				Button("About MinorDLNA") { AboutPanel.show() }
			}
			CommandGroup(replacing: .appSettings) {
				Button("Settings…") { SettingsWindow.shared.show(model: model) }
					.keyboardShortcut(",")
			}
		}
	}
}

private struct MenuContent: View {
	@Environment(AppModel.self) private var model
	@Environment(\.openWindow) private var openWindow

	var body: some View {
		@Bindable var model = model
		Text(model.settings.name)
		Text(model.statusText)
		if let waiting = model.updater.waiting {
			Divider()
			Text(waiting.isOverdue
				? "MinorDLNA \(waiting.version.description) has been waiting to be installed for \(waiting.days) days"
				: "MinorDLNA \(waiting.version.description) is ready")
			if waiting.installsOnQuit { Text("It will be installed when you quit the app") }
			Button("Restart and Update") { Task { await model.updater.restartAndUpdate() } }
			if let page = waiting.page { Button("What’s New") { NSWorkspace.shared.open(page) } }
		}
		if let st = model.tv.status, st.state != .stopped {
			Divider()
			Text(st.state == .paused ? "Paused on \(st.tv): \(st.title)" : "Playing on \(st.tv): \(st.title)")
			Button(st.state == .playing ? "Pause" : "Resume") { Task { await model.tv.command(st.state == .playing ? .pause : .play) } }
			Button("Stop") { Task { await model.tv.command(.stop) } }
		}
		Divider()
		Button("Open MinorDLNA…") {
			NSApp.activate()
			openWindow(id: "main")
		}
		Button("Open Web Page") {
			if let url = model.webURL { NSWorkspace.shared.open(url) }
		}
		Button("Settings…") {
			SettingsWindow.shared.show(model: model)
		}
		.keyboardShortcut(",")
		Toggle("Open at login", isOn: $model.launchAtLogin)
		Button("About MinorDLNA") { AboutPanel.show() }
		Divider()
		Button("Quit MinorDLNA") { NSApp.terminate(nil) }
			.keyboardShortcut("q")
	}
}
