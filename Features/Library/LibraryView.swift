import AppKit
import MinorUI
import SwiftUI

/// The main window: the overview and each library in the sidebar, search, the TV to play on and its remote control.
struct MainView: View {
	enum Page: Hashable, Codable {
		case overview
		case library(String)
	}

	@Environment(AppModel.self) private var model
	@SceneStorage("page") private var stored: String = "overview"
	@State private var categories: [BrowseEntry] = []
	@State private var query = ""

	private var page: Binding<Page?> {
		Binding(get: { stored == "overview" ? .overview : .library(stored) },
		        set: { stored = if case let .library(id) = $0 { id } else { "overview" } })
	}

	var body: some View {
		let tv = model.tv
		NavigationSplitView {
			List(selection: page) {
				Label("Overview", systemImage: "gauge.with.dots.needle.33percent").tag(Page.overview)
				Section("Library") {
					ForEach(categories) { Label($0.title, systemImage: "folder").tag(Page.library($0.id)) }
				}
			}
			.sidebarLine()
			.navigationSplitViewColumnWidth(min: 160, ideal: 190)
		} detail: {
			Group {
				if !query.trimmingCharacters(in: .whitespaces).isEmpty {
					NavigationStack { SearchResults(query: query).navigationDestination(for: String.self) { ContainerList(id: $0) } }
				} else if case let .library(id) = page.wrappedValue {
					NavigationStack { ContainerList(id: id).navigationDestination(for: String.self) { ContainerList(id: $0) } }
						.id(id) // back to the top when another library is picked
				} else {
					OverviewView()
				}
			}
			.safeAreaInset(edge: .bottom, spacing: 0) {
				VStack(spacing: 0) {
					if let err = tv.error {
						HStack {
							Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
							Spacer()
							Button("Close") { tv.error = nil }.buttonStyle(.link)
						}
						.padding(8)
						.background(.bar)
					}
					if let st = tv.status { RemoteBar(status: st) }
				}
			}
		}
		.searchable(text: $query, placement: .toolbar, prompt: "Search movies, shows, music")
		.toolbar { ToolbarItem(placement: .primaryAction) { TVPicker() } }
		.frame(minWidth: 720, minHeight: 460)
		// Categories appear and go away as folders are scanned.
		.task {
			if stored.hasPrefix("L") { stored = "overview" } // a page of 1.1, which listed libraries
			while !Task.isCancelled {
				let found = await model.browse("0")?.entries ?? []
				if found != categories { categories = found }
				try? await Task.sleep(for: .seconds(3))
			}
		}
	}
}

private extension View {
	/// The line between the sidebar and the content, the same in all Minor apps. The sidebar of macOS 26 floats and has none.
	@ViewBuilder
	func sidebarLine() -> some View {
		if #available(macOS 27, *) {
			overlay(alignment: .trailing) {
				Color(nsColor: MinorStyle.divider).frame(width: 1).ignoresSafeArea().allowsHitTesting(false)
			}
		} else {
			self
		}
	}
}

/// The entries of one container; reloads when playback ends, as positions change.
private struct ContainerList: View {
	@Environment(AppModel.self) private var model
	let id: String
	@State private var page: BrowsePage?
	@State private var missing = false

	var body: some View {
		Group {
			if let page {
				if page.entries.isEmpty {
					ContentUnavailableView(id == "0" ? "No Library" : "Empty", systemImage: "folder",
					                       description: Text(id == "0" ? "Add a folder in Settings." : ""))
				} else {
					List(page.entries) { EntryRow(entry: $0) }
				}
			} else if missing {
				ContentUnavailableView("The Item No Longer Exists", systemImage: "questionmark.folder")
			} else {
				ProgressView()
			}
		}
		.navigationTitle(page?.title ?? "")
		.task(id: "\(id)#\(model.tv.revision)#\(model.serverState)") {
			page = await model.browse(id)
			missing = page == nil
		}
	}
}

private struct SearchResults: View {
	@Environment(AppModel.self) private var model
	let query: String
	@State private var results: [BrowseEntry]?

	var body: some View {
		Group {
			if let results, results.isEmpty {
				ContentUnavailableView.search(text: query)
			} else if let results {
				List(results) { EntryRow(entry: $0) }
			} else {
				ProgressView()
			}
		}
		.navigationTitle("Search Results")
		.task(id: "\(query)#\(model.tv.revision)") {
			try? await Task.sleep(for: .milliseconds(250)) // typing
			guard !Task.isCancelled else { return }
			results = await model.search(query)
		}
	}
}

private struct EntryRow: View {
	@Environment(AppModel.self) private var model
	let entry: BrowseEntry

	var body: some View {
		let tv = model.tv
		let row = HStack(spacing: 10) {
			Art(url: model.artURL(entry.artPath), kind: entry.kind)
			VStack(alignment: .leading, spacing: 2) {
				Text(entry.title).lineLimit(1)
				HStack(spacing: 6) {
					if let d = entry.durationMs { Text(Self.time(d)) }
					if entry.watched {
						Label("Watched", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon)
					} else if entry.positionMs > 0, let d = entry.durationMs, d > 0 {
						ProgressView(value: Double(min(entry.positionMs, d)), total: Double(d)).frame(width: 60)
						Text("\(Self.time(d - entry.positionMs)) left")
					}
					if let n = entry.childCount, entry.kind == .folder { Text("\(n) items") }
				}
				.font(.subheadline)
				.foregroundStyle(.secondary)
			}
			Spacer()
			if entry.playable {
				if let st = tv.status, st.itemID == entry.id, st.state != .stopped, st.state != .noMedia {
					Button("Stop", systemImage: "stop.fill") { Task { await tv.command(.stop) } }
						.help("Stop playing on \(st.tv)")
				} else {
					let resume = entry.positionMs > 0 && !entry.watched
					Button(resume ? "Resume" : "Play", systemImage: "play.fill") { Task { await tv.play(entry) } }
						.disabled(tv.selected == nil)
						.help(tv.selected.map { String(localized: "Play on \($0.name)") } ?? String(localized: "Choose a TV first"))
				}
			}
		}
		.contextMenu {
			if entry.playable {
				Button("Play from the Start") { Task { await tv.play(entry, fromStart: true) } }.disabled(tv.selected == nil)
				if entry.watched || entry.positionMs > 0 {
					Button("Mark as Unwatched") { Task { await tv.forget(entry) } }
				}
			}
		}
		if entry.kind == .folder {
			NavigationLink(value: entry.id) { row }
		} else {
			row
		}
	}

	static func time(_ ms: Int) -> String {
		let s = max(ms, 0) / 1000
		return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
	}
}

private struct Art: View {
	let url: URL?
	let kind: BrowseEntry.Kind

	var body: some View {
		AsyncImage(url: url) { img in
			img.resizable().scaledToFit()
		} placeholder: {
			Image(systemName: Self.symbol(kind)).font(.title3).foregroundStyle(.secondary)
		}
		.frame(width: 44, height: 44)
		.clipShape(RoundedRectangle(cornerRadius: 6))
	}

	static func symbol(_ k: BrowseEntry.Kind) -> String {
		switch k {
		case .folder: "folder"
		case .video: "film"
		case .audio: "music.note"
		case .image: "photo"
		}
	}
}

private struct TVPicker: View {
	@Environment(AppModel.self) private var model

	var body: some View {
		let tv = model.tv
		Menu {
			ForEach(tv.devices) { d in
				// The system draws this checkmark, an image in a menu is hidden by macOS 27.
				Toggle(d.online ? d.name : String(localized: "\(d.name) (not found)"), isOn: Binding(get: { d.udn == tv.selected?.udn }, set: { _ in tv.selectedUDN = d.udn }))
			}
			if !tv.devices.isEmpty { Divider() }
			Button(tv.searching ? "Searching…" : "Find TVs") { Task { await tv.search() } }.disabled(tv.searching)
			if let d = tv.selected, !d.online, !d.mac.isEmpty {
				Button("Turn On \(d.name)") { Task { await tv.wake(d) } }
			}
		} label: {
			// The system would put its arrow right at the round edge.
			HStack(spacing: 6) {
				Image(systemName: "tv")
				Text(tv.selected?.name ?? String(localized: "TV")).lineLimit(1)
				Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
			}
			.padding(.horizontal, 8)
		}
		.menuIndicator(.hidden)
		.help("The TV to play on")
	}
}

/// Remote control of the playing TV.
private struct RemoteBar: View {
	@Environment(AppModel.self) private var model
	let status: TVStatus
	@State private var seeking: Double?
	@State private var volume: Double?
	/// Volume commands run one after another, so the TV ends at the last value.
	@State private var volumeTask: Task<Void, Never>?

	var body: some View {
		let tv = model.tv
		let playing = status.state == .playing
		VStack(alignment: .leading, spacing: 6) {
			HStack {
				VStack(alignment: .leading) {
					Text(status.title).font(.headline).lineLimit(1)
					Text("\(status.tv) · \(Self.stateText(status))").font(.subheadline).foregroundStyle(status.error == nil ? .secondary : Color.orange)
				}
				Spacer()
				if status.state != .stopped {
					Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
						Task { await tv.command(playing ? .pause : .play) }
					}
					.labelStyle(.iconOnly)
					.keyboardShortcut(.space, modifiers: [])
					Button("Stop", systemImage: "stop.fill") { Task { await tv.command(.stop) } }.labelStyle(.iconOnly)
				}
				if status.canVolume, status.state != .stopped {
					Button(status.muted ? "Unmute" : "Mute", systemImage: status.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
						Task { await tv.command(.mute(!status.muted)) }
					}
					.labelStyle(.iconOnly)
					TickSlider(value: volume ?? Double(status.volume), range: 0...100, ticks: 11, onChange: setVolume) {
						// Keep showing the dragged value until the last command is through.
						let last = volumeTask
						Task { await last?.value; volume = nil }
					}
					.frame(width: 150)
					.help("Volume")
				}
			}
			if status.durationMs > 0, status.state != .stopped {
				HStack {
					Text(EntryRow.time(Int(seeking ?? Double(status.positionMs)))).monospacedDigit()
					Slider(value: Binding(get: { seeking ?? Double(min(status.positionMs, status.durationMs)) }, set: { seeking = $0 }),
					       in: 0...Double(status.durationMs)) { editing in
						if !editing, let to = seeking { Task { await tv.command(.seek(ms: Int(to))); seeking = nil } }
					}
					Text(EntryRow.time(status.durationMs)).monospacedDigit()
				}
				.font(.caption)
			}
		}
		.padding(10)
		.background(.bar)
	}

	private func setVolume(_ v: Double) {
		guard v != (volume ?? Double(status.volume)) else { return }
		volume = v
		let previous = volumeTask, tv = model.tv
		volumeTask = Task {
			await previous?.value
			// A newer step is already waiting: skip this one.
			guard volume == nil || volume == v else { return }
			await tv.command(.volume(Int(v)))
		}
	}

	static func stateText(_ s: TVStatus) -> String {
		if let e = s.error { return e }
		return switch s.state {
		case .starting: String(localized: "Starting…")
		case .waking: String(localized: "Turning on the TV…")
		case .playing: String(localized: "Playing")
		case .paused: String(localized: "Paused")
		case .transitioning: String(localized: "Loading…")
		case .stopped, .noMedia: String(localized: "Stopped")
		}
	}
}

/// A system slider whose value snaps to tick marks drawn below the track, like the ones in System Settings.
private struct TickSlider: NSViewRepresentable {
	var value: Double
	var range: ClosedRange<Double>
	var ticks: Int
	var onChange: (Double) -> Void
	var onEnd: () -> Void

	func makeNSView(context: Context) -> NSSlider {
		let s = NSSlider(value: value, minValue: range.lowerBound, maxValue: range.upperBound,
		                 target: context.coordinator, action: #selector(Coordinator.changed(_:)))
		s.numberOfTickMarks = ticks
		s.allowsTickMarkValuesOnly = true
		s.tickMarkPosition = .below
		s.isContinuous = true
		s.setAccessibilityLabel(String(localized: "Volume"))
		return s
	}

	func updateNSView(_ s: NSSlider, context: Context) {
		context.coordinator.parent = self
		if !context.coordinator.tracking, s.doubleValue != value { s.doubleValue = value }
	}

	func makeCoordinator() -> Coordinator { Coordinator(self) }

	@MainActor final class Coordinator: NSObject {
		var parent: TickSlider
		var tracking = false

		init(_ parent: TickSlider) { self.parent = parent }

		@objc func changed(_ s: NSSlider) {
			parent.onChange(s.doubleValue)
			// The last action of a drag comes with the mouse up; keys and clicks end at once.
			let dragging = NSApp.currentEvent?.type == .leftMouseDragged || NSApp.currentEvent?.type == .leftMouseDown
			tracking = dragging
			if !dragging { parent.onEnd() }
		}
	}
}
