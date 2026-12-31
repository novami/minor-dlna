import AppKit

/// The standard About panel with what the app is, where it lives and whose work it uses.
@MainActor
enum AboutPanel {
	static func show() {
		NSApp.activate()
		NSApp.orderFrontStandardAboutPanel(options: [
			.applicationVersion: AppModel.version,
			// The build number equals the version, an empty one keeps it from showing twice.
			.version: "",
			.credits: credits,
		])
	}

	private static var credits: NSAttributedString {
		let centered = NSMutableParagraphStyle()
		centered.alignment = .center
		centered.paragraphSpacing = 6
		let plain: [NSAttributedString.Key: Any] = [
			.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
			.foregroundColor: NSColor.labelColor,
			.paragraphStyle: centered,
		]
		let text = NSMutableAttributedString()
		func add(_ string: String, link: URL? = nil) {
			var attributes = plain
			if let link { attributes[.link] = link }
			text.append(NSAttributedString(string: string, attributes: attributes))
		}
		let repository = "https://github.com/novami/minor-dlna"
		add(String(localized: "A media server for TVs and browsers on the local network.\n"))
		add(String(localized: "Project Website"), link: URL(string: repository))
		add(" · ")
		add(String(localized: "What’s New"), link: URL(string: "\(repository)/blob/main/CHANGELOG.md"))
		add(" · ")
		add(String(localized: "Support Development"), link: URL(string: "https://github.com/sponsors/novami"))
		add(String(localized: "\nDescriptions and posters come from Wikipedia (CC BY-SA 4.0) and Wikidata.\n"))
		if let url = Bundle.main.url(forResource: "THIRD-PARTY-LICENSES", withExtension: "txt") {
			add(String(localized: "Third-Party Licenses"), link: url)
		}
		return text
	}
}
