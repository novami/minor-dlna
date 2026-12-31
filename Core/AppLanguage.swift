import Foundation

/// The language the app runs in: Czech, or English for every other language of the system.
/// It also decides the language of titles from Wikidata and of the web page.
nonisolated enum AppLanguage {
	static let code = Bundle.main.preferredLocalizations.first == "cs" ? "cs" : "en"
}
