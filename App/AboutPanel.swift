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
		add("Mediální server pro televize a prohlížeče v místní síti.\n")
		add("Web projektu", link: URL(string: repository))
		add(" · ")
		add("Co je nového", link: URL(string: "\(repository)/blob/main/CHANGELOG.md"))
		add(" · ")
		add("Podpořit vývoj", link: URL(string: "https://github.com/sponsors/novami"))
		add("\nObsahuje ")
		add("FFmpeg", link: URL(string: "https://ffmpeg.org"))
		add(" pod licencí LGPL 2.1+. Popisy a plakáty pocházejí z Wikipedie (CC BY-SA 4.0) a Wikidat.\n")
		if let url = Bundle.main.url(forResource: "THIRD-PARTY-LICENSES", withExtension: "txt") {
			add("Licence třetích stran", link: url)
		}
		return text
	}
}
