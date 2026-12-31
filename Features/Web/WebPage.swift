import Foundation

/// The web interface, a single page in index.html. It is in the language of the app, as are the names the server sends.
nonisolated enum WebPage {
	static let index = Bundle.main.url(forResource: "index", withExtension: "html")
		.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.map { page($0, language: AppLanguage.code) } ?? ""

	static func page(_ html: String, language: String) -> String {
		html.replacing(#"<html lang="en">"#, with: #"<html lang="\#(language)">"#, maxReplacements: 1)
	}
}
