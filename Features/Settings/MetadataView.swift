import AppKit
import SwiftUI

struct MetadataTab: View {
	@Environment(AppModel.self) private var model
	@State private var filter = ""
	@State private var editing: MetaEntry?

	var body: some View {
		@Bindable var model = model
		VStack(alignment: .leading, spacing: 8) {
			Toggle("Download English titles, descriptions and posters of movies and shows from Wikidata and Wikipedia", isOn: $model.settings.metadata)
			if model.settings.metadata {
				TextField("Search titles", text: $filter).textFieldStyle(.roundedBorder)
				List(shown) { e in
					MetaRow(entry: e).contentShape(Rectangle())
						.contextMenu { Button("Edit…") { editing = e } }
						.onTapGesture(count: 2) { editing = e }
				}
				.overlay {
					if model.metaEntries.isEmpty { Text("No movies or shows yet.").foregroundStyle(.secondary) }
				}
				Text("Double-click a title to choose the right movie or show by hand.").font(.caption).foregroundStyle(.secondary)
			}
		}
		.padding()
		.task(id: model.settings.metadata) {
			while !Task.isCancelled {
				await model.refreshMetadata()
				try? await Task.sleep(for: .seconds(5))
			}
		}
		.sheet(item: $editing) { MetaEditor(entry: $0) }
	}

	private var shown: [MetaEntry] {
		let f = filter.trimmingCharacters(in: .whitespaces)
		guard !f.isEmpty else { return model.metaEntries }
		return model.metaEntries.filter { e in
			[e.fileTitle, e.title ?? ""].contains { $0.localizedStandardContains(f) }
		}
	}
}

private struct MetaRow: View {
	let entry: MetaEntry

	var body: some View {
		HStack(spacing: 10) {
			Poster(url: entry.poster).frame(width: 32, height: 48)
			VStack(alignment: .leading) {
				Text(entry.title.map { t in entry.year.map { "\(t) (\($0))" } ?? t } ?? fileName)
				Text(detail).font(.caption).foregroundStyle(.secondary)
			}
			Spacer()
			if entry.isShow { Text("Show").font(.caption).foregroundStyle(.secondary) }
		}
	}

	private var fileName: String { entry.fileYear.map { "\(entry.fileTitle) (\($0))" } ?? entry.fileTitle }

	private var detail: String {
		switch entry.status {
		case .pending where entry.checked: String(localized: "Not found: \(fileName)")
		case .pending: String(localized: "Looking up…")
		case .auto: String(localized: "File: \(fileName)")
		case .manual: String(localized: "Chosen by hand · file: \(fileName)")
		case .none: String(localized: "No metadata · file: \(fileName)")
		}
	}
}

private struct Poster: View {
	let url: URL?

	var body: some View {
		if let url, let img = NSImage(contentsOf: url) {
			Image(nsImage: img).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 3))
		} else {
			RoundedRectangle(cornerRadius: 3).fill(.quaternary)
		}
	}
}

private struct MetaEditor: View {
	@Environment(AppModel.self) private var model
	@Environment(\.dismiss) private var dismiss
	let entry: MetaEntry
	@State private var query = ""
	@State private var results: [MetaCandidate]?
	@State private var busy = false
	@State private var error: String?

	var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			Text(entry.fileYear.map { "\(entry.fileTitle) (\($0))" } ?? entry.fileTitle).font(.headline)
			HStack {
				TextField("Title of a movie or show", text: $query).textFieldStyle(.roundedBorder).onSubmit(search)
				Button("Search", action: search).disabled(busy || query.trimmingCharacters(in: .whitespaces).isEmpty)
			}
			List(results ?? []) { c in
				Button { run { try await model.setMetadata(entry.id, wikidata: c.id) } } label: {
					VStack(alignment: .leading) {
						Text(c.year.map { "\(c.title) (\($0))" } ?? c.title)
						if !c.description.isEmpty { Text(c.description).font(.caption).foregroundStyle(.secondary) }
					}
					.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
				}
				.buttonStyle(.plain)
				.disabled(busy)
			}
			.overlay {
				if busy { ProgressView() } else if results?.isEmpty == true { Text("Nothing found.").foregroundStyle(.secondary) }
			}
			if let error { Text(error).foregroundStyle(.orange) }
			HStack {
				Button("No Metadata") { run { try await model.setMetadata(entry.id, wikidata: nil) } }
				Button("Look Up Again") {
					Task {
						await model.rematchMetadata(entry.id)
						dismiss()
					}
				}
				Spacer()
				Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
			}
			.disabled(busy)
		}
		.padding()
		.frame(width: 480, height: 420)
		.onAppear {
			query = entry.fileTitle
			search()
		}
	}

	private func search() {
		let q = query.trimmingCharacters(in: .whitespaces)
		guard !q.isEmpty else { return }
		busy = true
		error = nil
		Task {
			do { results = try await model.searchMetadata(entry.id, q) } catch { self.error = String(localized: "The search failed: \(error.localizedDescription)") }
			busy = false
		}
	}

	/// Saving a match downloads details and the poster, which takes a few seconds.
	private func run(_ body: @escaping () async throws -> Void) {
		busy = true
		error = nil
		Task {
			do {
				try await body()
				dismiss()
			} catch {
				self.error = String(localized: "Saving failed: \(error.localizedDescription)")
			}
			busy = false
		}
	}
}
