import MinorUpdater
import SwiftUI

/// One tab of the settings window: the error banner above the content.
struct SettingsPage<Content: View>: View {
	@Environment(AppModel.self) private var model
	@ViewBuilder let content: () -> Content

	var body: some View {
		VStack(spacing: 0) {
			if let error = model.error {
				HStack {
					Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
					Text(error).textSelection(.enabled)
					Spacer()
					Button("Close") { model.error = nil }
				}
				.padding(10)
				.background(.orange.opacity(0.12))
			}
			content()
		}
		.frame(width: 620, height: 480)
		.task { await model.watchStatus() }
	}
}

struct GeneralTab: View {
	@Environment(AppModel.self) private var model

	var body: some View {
		@Bindable var model = model
		Form {
			Section("Server") {
				EditRow(title: String(localized: "Name on the TV"), value: model.settings.name) { model.settings.name = $0.trimmingCharacters(in: .whitespaces) }
				EditRow(
					title: String(localized: "Port"), value: String(model.settings.port),
					hint: String(localized: "A number from \(String(Settings.portRange.lowerBound)) to \(String(Settings.portRange.upperBound))."),
					isValid: { Int($0).map(Settings.portRange.contains) ?? false },
					save: { if let port = Int($0) { model.settings.port = port } }
				)
			}
			Section("Playback on TV") {
				Toggle("Play the next episode after one ends", isOn: $model.settings.autoNextEpisode)
			}
			WebSection()
			Section("App") {
				Toggle("Open at login", isOn: $model.launchAtLogin)
			}
		}
		.formStyle(.grouped)
	}
}

struct UpdatesTab: View {
	@Environment(AppModel.self) private var model

	var body: some View {
		Form {
			UpdatesSection(updater: model.updater, labels: .init(
				title: String(localized: "Updates"),
				automatic: String(localized: "Automatic updates"),
				currentVersion: String(localized: "Current version"),
				lastCheck: String(localized: "Last check"),
				checkFailed: String(localized: "The last check failed."),
				never: String(localized: "Never"),
				checkNow: String(localized: "Check and Update Now"),
				available: { String(localized: "Version \($0) is available.") },
				readOnlyLocation: String(localized: "The app folder is read-only for you, so the update is installed into ~/Applications. Only if that fails, the administrator password is asked."),
				ready: { String(localized: "Version \($0) is ready. It will be installed when you quit the app.") },
				downloading: String(localized: "Downloading the update…"),
				installing: String(localized: "Installing and restarting the app…"),
				restartNeeded: String(localized: "The update is installed. Quit the app to finish, it will reopen by itself."),
				translocated: String(localized: "The app runs from a temporary read-only copy and cannot update itself. Removing the quarantine mark of the app fixes it."),
				removeQuarantine: String(localized: "Remove Quarantine and Restart"),
				reason: { UpdateFailure.text($0) }
			))
		}
		.formStyle(.grouped)
	}
}

struct LibrariesTab: View {
	@Environment(AppModel.self) private var model
	@State private var importing = false
	/// Library the picked folders go to; nil creates a new one.
	@State private var target: Library.ID?

	var body: some View {
		@Bindable var model = model
		Form {
			if model.settings.libraries.isEmpty {
				Text("No library yet. Add a folder with movies, shows, photos or music.")
					.foregroundStyle(.secondary)
			}
			ForEach($model.settings.libraries) { $lib in
				Section {
					EditRow(title: String(localized: "Name"), value: lib.name) { lib.name = $0.trimmingCharacters(in: .whitespaces) }
					ForEach(lib.paths, id: \.self) { path in
						HStack {
							Image(systemName: "folder")
							Text(path).lineLimit(1).truncationMode(.middle).help(path)
							Spacer()
							Button("Remove", systemImage: "minus.circle") { lib.paths.removeAll { $0 == path } }
								.labelStyle(.iconOnly).buttonStyle(.borderless)
						}
					}
					HStack {
						Button("Add Folder…") { pick(into: lib.id) }
						Spacer()
						Button("Delete Library", role: .destructive) {
							model.settings.libraries.removeAll { $0.id == lib.id }
						}
					}
				}
			}
			Section {
				Button("New Library…") { pick(into: nil) }
			} footer: {
				Text("""
					Content sorts itself: sound is Music, pictures are Photos, a video marked as an episode (S01E02, 1x02, a season folder) \
					is in Shows, a video with a year in its name in Movies and the rest in Videos. A home video named like an existing \
					movie or show may get its poster and description. Rename the file to fix it, or use the Metadata tab.
					""")
			}
		}
		.formStyle(.grouped)
		.fileImporter(isPresented: $importing, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
			if case .success(let urls) = result { model.addFolders(urls, to: target) }
		}
	}

	private func pick(into id: Library.ID?) {
		target = id
		importing = true
	}
}

struct TranscodeTab: View {
	@Environment(AppModel.self) private var model

	var body: some View {
		@Bindable var model = model
		Form {
			Section {
				LabeledContent("Conversions at the same time") {
					HStack(spacing: 8) {
						Text(String(model.settings.transcode.maxSessions))
							.monospacedDigit()
							.frame(minWidth: 32)
							.padding(.vertical, 3)
							.background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
						Stepper("", value: $model.settings.transcode.maxSessions, in: TranscodeSettings.sessionRange)
							.labelsHidden()
					}
				}
			} footer: {
				Text("Only what the TV cannot play itself is converted: video to MPEG-TS with H.264 picture and AAC or AC-3 sound, music to FLAC. A change restarts the server.")
			}
			Section {
				Toggle("The TV plays DTS sound", isOn: $model.settings.transcode.dts)
			} footer: {
				Text("Some LG models (2020–2022) do not support DTS. If a movie with DTS plays without sound, turn this off and the sound will be converted.")
			}
		}
		.formStyle(.grouped)
	}
}

struct DevicesTab: View {
	@Environment(AppModel.self) private var model

	var body: some View {
		Form {
			Section {
				let clients = model.status?.clients ?? []
				if clients.isEmpty {
					Text("No TV or player has connected yet. Open MinorDLNA on the TV.").foregroundStyle(.secondary)
				}
				ForEach(clients) { c in
					Picker(selection: Binding(get: { c.chosen ?? "" }, set: { model.choose(profile: $0.isEmpty ? nil : $0, for: c.ip) })) {
						Text("Automatic (\(ProfileOption.label(c.detected)))").tag("")
						ForEach(ProfileOption.all) { Text($0.label).tag($0.id) }
					} label: {
						Text(c.ip)
						Text(c.ident.isEmpty ? String(localized: "Not connected yet") : c.ident).lineLimit(1).truncationMode(.tail).help(c.ident)
					}
				}
			} footer: {
				Text("The profile decides what the device plays itself and what is converted for it. A change applies at once.")
			}
		}
		.formStyle(.grouped)
	}
}

struct StorageTab: View {
	@Environment(AppModel.self) private var model
	@State private var clearing = false

	var body: some View {
		Form {
			Section {
				LabeledContent("Thumbnails, posters and photos for the TV") {
					if let size = model.cacheSize {
						Text(size, format: .byteCount(style: .file))
					} else {
						ProgressView().controlSize(.small)
					}
				}
				HStack {
					Spacer()
					Button("Clear Cache") {
						clearing = true
						Task {
							await model.clearCache()
							clearing = false
						}
					}
					.disabled(clearing || model.cacheSize == 0)
				}
			} footer: {
				Text("Thumbnails are made again the next time you browse on the TV, posters are downloaded from Wikipedia again at once.")
			}
			Section("Location") {
				LabeledContent("Settings and index", value: AppPaths.support.path)
				LabeledContent("Cache", value: CacheStorage.dir.path)
			}
		}
		.formStyle(.grouped)
		.task { await model.refreshCacheSize() }
	}
}

struct WebSection: View {
	@Environment(AppModel.self) private var model
	var body: some View {
		@Bindable var model = model
		Section {
			Toggle("Allow access from other devices", isOn: $model.settings.remote.enabled)
			EditRow(
				title: String(localized: "PIN or password"),
				value: model.settings.remote.passwordHash.isEmpty ? String(localized: "Not set") : String(localized: "Set"),
				placeholder: String(localized: "At least \(WebPassword.minLength) characters"),
				secure: true,
				hint: String(localized: "It is saved in the Keychain, signed-in devices are signed out."),
				isValid: { $0.count >= WebPassword.minLength },
				save: { await model.setPassword($0) }
			)
			if model.settings.remote.enabled, model.settings.remote.passwordHash.isEmpty {
				Text("Access stays off until a PIN or password is set.").foregroundStyle(.orange)
			}
			if model.settings.remote.active {
				ForEach(model.remoteURLs, id: \.self) { url in
					LabeledContent("Address") { Text(url).textSelection(.enabled) }
				}
			}
		} header: {
			Text("Web page")
		} footer: {
			Text("On this Mac it opens without a password from the menu bar. Other devices on the local network sign in with a PIN or password, which is kept in the Keychain. It is off by default.")
			Text("The password protects only the web page. TVs and DLNA players reach the files without it.")
		}
	}
}
