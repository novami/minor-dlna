import SwiftUI

struct OverviewView: View {
	@Environment(AppModel.self) private var model

	var body: some View {
		Form {
			Section {
				LabeledContent("Name on the TV", value: model.settings.name)
				LabeledContent("Status") { Text(model.statusText).textSelection(.enabled) }
			}
			LibrariesSection(status: model.status) { SettingsWindow.shared.show(model: model) }
			TranscodesSection(sessions: model.status?.transcodes ?? [])
			Section("Devices") {
				let clients = (model.status?.clients ?? []).filter { $0.lastSeen != .distantPast }
				if clients.isEmpty {
					Text("No TV or player has connected yet.").foregroundStyle(.secondary)
				}
				ForEach(clients) { c in
					LabeledContent {
						Text(c.lastSeen, format: .relative(presentation: .named))
					} label: {
						Text(c.ip)
						Text(ProfileOption.label(c.chosen ?? c.detected))
					}
				}
			}
		}
		.formStyle(.grouped)
		.navigationTitle("Overview")
		.task { await model.watchStatus() }
	}
}

private struct LibrariesSection: View {
	@Environment(AppModel.self) private var model
	let status: ServerStatus?
	let openSettings: () -> Void

	var body: some View {
		Section {
			if model.settings.libraries.isEmpty {
				HStack {
					Text("No library yet.").foregroundStyle(.secondary)
					Spacer()
					Button("Add in Settings…", action: openSettings)
				}
			}
			ForEach(model.settings.libraries) { lib in
				let ls = status?.libraries.first { $0.id == lib.id }
				LabeledContent {
					if let ls { Text("\(ls.items) items") } else { Text("–") }
				} label: {
					Text(lib.name)
					if let ls, ls.probing > 0 { Text("Reading lengths and codecs: \(ls.probing) left") }
					ForEach(ls?.missingPaths ?? [], id: \.self) { path in
						Text("Folder not available: \(path)").foregroundStyle(.orange)
					}
				}
			}
		} header: {
			HStack {
				Text("Libraries")
				if status?.scanning == true {
					ProgressView().controlSize(.small)
					Text("Scanning…").foregroundStyle(.secondary)
				}
			}
		}
	}
}

private struct TranscodesSection: View {
	let sessions: [TranscodeSession]

	var body: some View {
		Section("Conversions") {
			if sessions.isEmpty {
				Text("Nothing is being converted.").foregroundStyle(.secondary)
			}
			ForEach(sessions) { s in
				LabeledContent {
					Text(timerInterval: s.began...Date.distantFuture, countsDown: false).monospacedDigit()
				} label: {
					Text(s.title)
					Text("\(s.client) · \(s.plan)")
				}
			}
		}
	}
}
