import Foundation

/// The web interface, a single page in index.html.
nonisolated enum WebPage {
	static let index = Bundle.main.url(forResource: "index", withExtension: "html")
		.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
}
