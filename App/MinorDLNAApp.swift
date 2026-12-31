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
			installedTitle: "Aplikace byla aktualizována",
			installedText: { "MinorDLNA se aktualizovala z verze \($0) na \($1)." },
			failedTitle: "Aktualizace se nezdařila",
			failedText: { version, reason in
				reason.map { "Verzi \(version) se nepodařilo nainstalovat. \(UpdateFailure.text($0))" }
					?? "Verze \(version) se nenainstalovala, dál běží předchozí."
			},
			whatsNew: "Co je nového",
			releasePage: "Otevřít stránku vydání"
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
				Image(nsImage: MenuBarIcon.withDot).accessibilityLabel("MinorDLNA, čeká aktualizace")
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
				Button("O aplikaci MinorDLNA") { AboutPanel.show() }
			}
			CommandGroup(replacing: .appSettings) {
				Button("Nastavení…") { SettingsWindow.shared.show(model: model) }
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
				? "MinorDLNA \(waiting.version.description) čeká na instalaci už \(waiting.days) dní"
				: "MinorDLNA \(waiting.version.description) je připravená")
			if waiting.installsOnQuit { Text("Nainstaluje se při ukončení aplikace") }
			Button("Restartovat a aktualizovat") { Task { await model.updater.restartAndUpdate() } }
			if let page = waiting.page { Button("Co je nového") { NSWorkspace.shared.open(page) } }
		}
		if let st = model.tv.status, st.state != .stopped {
			Divider()
			Text("\(st.state == .paused ? "Pozastaveno" : "Hraje") na \(st.tv): \(st.title)")
			Button(st.state == .playing ? "Pozastavit" : "Pokračovat") { Task { await model.tv.command(st.state == .playing ? .pause : .play) } }
			Button("Zastavit") { Task { await model.tv.command(.stop) } }
		}
		Divider()
		Button("Otevřít MinorDLNA…") {
			NSApp.activate()
			openWindow(id: "main")
		}
		Button("Otevřít webové rozhraní") {
			if let url = model.webURL { NSWorkspace.shared.open(url) }
		}
		Button("Nastavení…") {
			SettingsWindow.shared.show(model: model)
		}
		.keyboardShortcut(",")
		Toggle("Spouštět při přihlášení", isOn: $model.launchAtLogin)
		Button("O aplikaci MinorDLNA") { AboutPanel.show() }
		Divider()
		Button("Ukončit MinorDLNA") { NSApp.terminate(nil) }
			.keyboardShortcut("q")
	}
}
