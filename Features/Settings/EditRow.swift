import SwiftUI

/// A settings row that shows the current value and a chevron. Clicking it opens a sheet with the field,
/// like the personal details in System Settings.
struct EditRow: View {
	let title: String
	let value: String
	var placeholder = ""
	var secure = false
	var hint: String?
	/// Whether the typed text can be saved.
	var isValid: (String) -> Bool = { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
	let save: (String) async -> Void

	@State private var editing = false
	@State private var draft = ""
	@State private var saving = false

	var body: some View {
		Button {
			draft = secure ? "" : value
			editing = true
		} label: {
			LabeledContent(title) {
				HStack(spacing: 6) {
					Text(value).foregroundStyle(.secondary)
					Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
				}
			}
			.contentShape(Rectangle())
		}
		.buttonStyle(.plain)
		.sheet(isPresented: $editing) { sheet }
	}

	private var sheet: some View {
		VStack(spacing: 0) {
			Form {
				Section {
					if secure {
						SecureField(title, text: $draft, prompt: Text(placeholder))
					} else {
						TextField(title, text: $draft, prompt: Text(placeholder))
					}
				} footer: {
					if let hint { Text(hint) }
				}
			}
			.formStyle(.grouped)
			HStack {
				Spacer()
				Button("Zrušit", role: .cancel) { editing = false }
					.keyboardShortcut(.cancelAction)
				Button("Uložit") {
					saving = true
					Task {
						await save(draft)
						saving = false
						editing = false
					}
				}
				.keyboardShortcut(.defaultAction)
				.disabled(saving || !isValid(draft))
			}
			.padding([.horizontal, .bottom])
		}
		.frame(width: 420)
		.fixedSize(horizontal: false, vertical: true)
	}
}
