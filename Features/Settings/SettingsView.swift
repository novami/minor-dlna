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
					Button("Zavřít") { model.error = nil }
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
				EditRow(title: "Název na televizi", value: model.settings.name) { model.settings.name = $0.trimmingCharacters(in: .whitespaces) }
				EditRow(
					title: "Port", value: String(model.settings.port),
					hint: "Číslo od \(Settings.portRange.lowerBound) do \(Settings.portRange.upperBound).",
					isValid: { Int($0).map(Settings.portRange.contains) ?? false },
					save: { if let port = Int($0) { model.settings.port = port } }
				)
			}
			Section("Přehrávání na TV") {
				Toggle("Po dohrání dílu spustit další", isOn: $model.settings.autoNextEpisode)
			}
			WebSection()
			Section("Aplikace") {
				Toggle("Spouštět při přihlášení", isOn: $model.launchAtLogin)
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
				title: "Aktualizace",
				automatic: "Automatické aktualizace",
				currentVersion: "Aktuální verze",
				lastCheck: "Poslední kontrola",
				checkFailed: "Poslední kontrola se nezdařila.",
				never: "Dosud nikdy",
				checkNow: "Zkontrolovat a případně aktualizovat nyní",
				postponed: "Aktualizace se nainstaluje, jakmile aplikace nebude streamovat.",
				downloading: "Stahuji aktualizaci…",
				installing: "Staženo. Instaluji a restartuji aplikaci…",
				restartNeeded: "Aktualizace je nainstalovaná. Ukonči aplikaci, znovu se otevře sama.",
				translocated: "Aplikace běží z dočasné kopie jen pro čtení a nemůže se sama aktualizovat. Pomůže odstranění karanténní značky aplikace.",
				removeQuarantine: "Odstranit karanténu a restartovat",
				reason: { $0 == "Updates are disabled for unsigned builds" ? "Aktualizace jsou u nepodepsaných sestavení vypnuté." : $0 }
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
				Text("Zatím žádná knihovna. Přidejte složku s filmy, seriály, fotkami nebo hudbou.")
					.foregroundStyle(.secondary)
			}
			ForEach($model.settings.libraries) { $lib in
				Section {
					EditRow(title: "Název", value: lib.name) { lib.name = $0.trimmingCharacters(in: .whitespaces) }
					ForEach(lib.paths, id: \.self) { path in
						HStack {
							Image(systemName: "folder")
							Text(path).lineLimit(1).truncationMode(.middle).help(path)
							Spacer()
							Button("Odebrat", systemImage: "minus.circle") { lib.paths.removeAll { $0 == path } }
								.labelStyle(.iconOnly).buttonStyle(.borderless)
						}
					}
					HStack {
						Button("Přidat složku…") { pick(into: lib.id) }
						Spacer()
						Button("Smazat knihovnu", role: .destructive) {
							model.settings.libraries.removeAll { $0.id == lib.id }
						}
					}
				}
			}
			Section {
				Button("Nová knihovna…") { pick(into: nil) }
			} footer: {
				Text("""
					Obsah se třídí sám: zvuk je Hudba, obrázky Fotky, video s označením dílu (S01E02, 1x02, složka série) Seriály, \
					video s rokem v názvu Filmy a ostatní Videa. Pozor: domácí video pojmenované stejně jako existující film nebo \
					seriál může dostat jeho plakát a popis. Opravíte to přejmenováním souboru, nebo na kartě Metadata.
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
			if model.status?.ffmpeg == false {
				Text("ffmpeg nenalezen, převod nefunguje. Nainstalujte aplikaci znovu.").foregroundStyle(.orange)
			}
			Section {
				LabeledContent("Nejvýš souběžných převodů") {
					HStack(spacing: 8) {
						Text(String(model.settings.transcode.maxSessions))
							.monospacedDigit()
							.frame(minWidth: 32)
							.padding(.vertical, 3)
							.background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
						Stepper("", value: $model.settings.transcode.maxSessions, in: TranscodeSettings.sessionRange)
							.labelsHidden()
					}
				}
			} footer: {
				Text("Převádí se jen to, co televize sama nepřehraje: video do MPEG-TS s obrazem H.264 a zvukem AAC nebo AC-3, hudba do FLAC. Změna restartuje server.")
			}
			Section {
				Toggle("Televize přehrává zvuk DTS", isOn: $model.settings.transcode.dts)
			} footer: {
				Text("Některé modely LG (2020–2022) DTS neumí. Když film s DTS hraje bez zvuku, vypněte to a zvuk se převede.")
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
					Text("Zatím se nepřipojila žádná televize ani přehrávač. Otevřete MinorDLNA na televizi.").foregroundStyle(.secondary)
				}
				ForEach(clients) { c in
					Picker(selection: Binding(get: { c.chosen ?? "" }, set: { model.choose(profile: $0.isEmpty ? nil : $0, for: c.ip) })) {
						Text("Automaticky (\(ProfileOption.label(c.detected)))").tag("")
						ForEach(ProfileOption.all) { Text($0.label).tag($0.id) }
					} label: {
						Text(c.ip)
						Text(c.ident.isEmpty ? "Dosud se nepřipojilo" : c.ident).lineLimit(1).truncationMode(.tail).help(c.ident)
					}
				}
			} footer: {
				Text("Profil určuje, co zařízení přehraje samo a co se mu převede. Změna platí hned.")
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
				LabeledContent("Náhledy, plakáty a fotky pro televizi") {
					if let size = model.cacheSize {
						Text(size, format: .byteCount(style: .file))
					} else {
						ProgressView().controlSize(.small)
					}
				}
				HStack {
					Spacer()
					Button("Smazat mezipaměť") {
						clearing = true
						Task {
							await model.clearCache()
							clearing = false
						}
					}
					.disabled(clearing || model.cacheSize == 0)
				}
			} footer: {
				Text("Náhledy se při dalším procházení na televizi vytvoří znovu, plakáty se hned znovu stáhnou z Wikipedie.")
			}
			Section("Umístění") {
				LabeledContent("Nastavení a index", value: AppPaths.support.path)
				LabeledContent("Mezipaměť", value: CacheStorage.dir.path)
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
			Toggle("Povolit přístup z jiných zařízení", isOn: $model.settings.remote.enabled)
			EditRow(
				title: "PIN nebo heslo",
				value: model.settings.remote.passwordHash.isEmpty ? "Nenastaveno" : "Nastaveno",
				placeholder: "Aspoň \(WebPassword.minLength) znaků",
				secure: true,
				hint: "Uloží se do Klíčenky, přihlášená zařízení se odhlásí.",
				isValid: { $0.count >= WebPassword.minLength },
				save: { await model.setPassword($0) }
			)
			if model.settings.remote.enabled, model.settings.remote.passwordHash.isEmpty {
				Text("Bez PINu nebo hesla zůstane přístup vypnutý.").foregroundStyle(.orange)
			}
			if model.settings.remote.active {
				ForEach(model.remoteURLs, id: \.self) { url in
					LabeledContent("Adresa") { Text(url).textSelection(.enabled) }
				}
			}
		} header: {
			Text("Webové rozhraní")
		} footer: {
			Text("Na tomto Macu se otevře bez hesla přes menu v liště. Jiná zařízení v místní síti se přihlásí PINem nebo heslem, které je uložené v Klíčence. Výchozí stav je vypnuto.")
			Text("Heslo chrání jen web. Televize a přehrávače DLNA se k souborům dostanou bez hesla.")
		}
	}
}
