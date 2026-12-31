import Foundation
import Network

nonisolated struct ServerConfig: Sendable, Equatable {
	var name: String
	var uuid: UUID
	var port: Int
	var libraries: [Library]
	var version: String
	/// Image the device icons are rendered from (the app's .icns).
	var iconURL: URL?
	var databaseURL: URL
	var transcode: TranscodeSettings
	var remote: RemoteSettings
	var metadata: Bool
	var autoNextEpisode: Bool

	init(settings: Settings, version: String, iconURL: URL?, databaseURL: URL = Store.defaultURL) {
		name = settings.name.trimmingCharacters(in: .whitespaces).isEmpty ? "MinorDLNA" : settings.name
		uuid = settings.uuid
		port = settings.port
		libraries = settings.libraries
		self.version = version
		self.iconURL = iconURL
		self.databaseURL = databaseURL
		transcode = settings.transcode
		remote = settings.remote
		metadata = settings.metadata
		autoNextEpisode = settings.autoNextEpisode
	}
}

nonisolated enum ServerState: Sendable, Equatable {
	case stopped
	case starting
	case running(port: Int, addresses: [String])
	case failed(String)
}

/// Runs the HTTP server and SSDP for one configuration; start() again to apply a new one.
actor MediaServer {
	/// State changes in order; consume from one task.
	nonisolated let states: AsyncStream<ServerState>
	private let continuation: AsyncStream<ServerState>.Continuation
	private var task: Task<Void, Never>?
	/// Kept open across restarts.
	private var store: (url: URL, store: Store)?
	private var running: (routes: Routes, scanner: LibraryScanner, libraries: [IndexedLibrary])?
	/// Outlives restarts, so web users stay logged in.
	private let web = WebAccess()

	init() { (states, continuation) = AsyncStream.makeStream() }

	private nonisolated func onState(_ s: ServerState) { continuation.yield(s) }

	func start(_ config: ServerConfig) async {
		await stop()
		onState(.starting)
		let ssdp = SSDPService(uuid: config.uuid.uuidString.lowercased(), port: config.port, serverHeader: Self.serverHeader(config.version),
		                       services: [Descriptions.cdsType, Descriptions.cmsType])
		let store: Store, libraries: [IndexedLibrary]
		do {
			store = try openStore(config.databaseURL)
			let ids = try store.syncLibraries(config.libraries)
			libraries = config.libraries.compactMap { l in ids[l.id].map { IndexedLibrary(id: $0, library: l) } }
		} catch {
			AppLog.server.error("index unavailable: \(error, privacy: .public)")
			onState(.failed(String(localized: "The library index cannot be opened: \(String(describing: error))")))
			return
		}
		web.configure(config.remote)
		var r = Routes(config: config, store: store, libraries: libraries, web: web)
		let meta = config.metadata ? MetadataService(store: store, onChange: r.contentChanged) : nil
		r.meta = meta
		let routes = r
		let scanner = LibraryScanner(store: store, libraries: libraries) { _ in
			meta?.kick()
			Task { await routes.cds.notifyAll() }
		}
		let onState = { @Sendable (s: ServerState) in self.onState(s) }
		let router = routes.router()
		let http = HTTPServer(port: config.port, serverName: Self.serverHeader(config.version)) { await router.handle($0) }
		let services: [any BackgroundService] = [ssdp, scanner, routes.tv] + (meta.map { [$0] } ?? [])
		running = (routes, scanner, libraries)
		task = Task {
			await withTaskGroup(of: Bool.self) { group in
				group.addTask {
					do {
						try await http.run {
							onState(.running(port: config.port, addresses: LANInterface.all().map(\.ip)))
							AppLog.server.info("listening on port \(config.port)")
						}
					} catch {
						if !Task.isCancelled {
							AppLog.server.error("server failed: \(error, privacy: .public)")
							onState(.failed(Self.describe(error, port: config.port)))
							return true
						}
					}
					return false
				}
				for service in services {
					group.addTask {
						await service.run()
						return false
					}
				}
				var failed = false
				for await f in group where f && !failed {
					failed = true
					group.cancelAll()
				}
				if !failed { onState(.stopped) }
			}
		}
	}

	private func openStore(_ url: URL) throws -> Store {
		if let store, store.url == url { return store.store }
		let s = try Store(url: url)
		store = (url, s)
		return s
	}

	func stop() async {
		guard let task else { return }
		task.cancel()
		await task.value
		await running?.routes.web.hls.stopAll()
		self.task = nil
		running = nil
	}

	/// nil while the server is not running.
	func status() -> ServerStatus? {
		guard let (routes, scanner, libraries) = running else { return nil }
		let counts = routes.store.counts(), missing = scanner.missingRoots()
		return ServerStatus(
			libraries: libraries.map { l in
				LibraryStatus(id: l.library.id, items: counts[l.id]?.items ?? 0, probing: counts[l.id]?.probing ?? 0, missingPaths: missing[l.id] ?? [])
			},
			scanning: scanner.scanning, transcodes: routes.transcoder.current, clients: routes.profiles.list())
	}

	/// Applies web access settings without a restart; a new password logs everybody out.
	func setRemote(_ remote: RemoteSettings) { web.configure(remote) }

	// MARK: Metadata by hand; nil or empty while the server or metadata is off.

	func metadataEntries() -> [MetaEntry] { (try? running?.routes.meta?.entries()) ?? [] }

	func metadataSearch(_ id: Int64, _ query: String) async throws -> [MetaCandidate] {
		guard let meta = running?.routes.meta else { return [] }
		return try await meta.search(id, query)
	}

	/// nil wikidata: no metadata for the title.
	func metadataSet(_ id: Int64, wikidata: String?) async throws {
		try await running?.routes.meta?.set(id, wikidata: wikidata)
	}

	func metadataRematch(_ id: Int64) throws { try running?.routes.meta?.rematch(id) }

	/// Deletes thumbnails and posters; posters are downloaded again right away.
	func clearCache() throws {
		try CacheStorage.clear()
		guard let meta = running?.routes.meta else { return }
		try meta.refetchMissingPosters()
		meta.kick()
	}

	// MARK: Library

	/// A container's entries; nil when it does not exist (anymore).
	func browse(_ id: String) -> BrowsePage? { try? running?.routes.catalog.page(id) }

	func search(_ query: String) -> [BrowseEntry] { running?.routes.catalog.search(query).map(BrowseEntry.init) ?? [] }

	/// Marks an item as never played.
	func forgetProgress(_ id: String) {
		guard let routes = running?.routes, let path = routes.catalog.media(id.dropFirst())?.indexPath else { return }
		do { try routes.store.clearPlayState(path: path) } catch {
			AppLog.server.warning("clear progress: \(error, privacy: .public)")
			return
		}
		routes.contentChanged()
	}

	// MARK: Play on TV

	private var tv: TVController {
		get throws {
			guard let tv = running?.routes.tv else { throw TVError(String(localized: "The server is not running.")) }
			return tv
		}
	}

	func tvDevices() async -> [Renderer] { await running?.routes.tv.devices() ?? [] }
	func tvSearch() async throws -> [Renderer] { try await tv.search() }
	func tvWake(_ udn: String) async throws { try await tv.wake(udn) }
	/// Applies to the running session too.
	func setAutoNextEpisode(_ on: Bool) async { await running?.routes.tv.setAutoNext(on) }
	func tvStatus() async -> TVStatus? { await running?.routes.tv.status() }
	func tvCommand(_ c: TVCommand) async throws { try await tv.command(c) }

	/// fromMs > 0 resumes there.
	func tvPlay(udn: String, itemID: String, fromMs: Int = 0) async throws {
		try await tv.play(udn: udn, id: itemID, fromMs: fromMs)
	}

	/// Applies hand-picked client profiles without a restart.
	func chooseProfiles(_ clients: [String: String]) {
		running?.routes.profiles.choose(clients)
	}

	static func serverHeader(_ version: String) -> String {
		let v = ProcessInfo.processInfo.operatingSystemVersion
		return "macOS/\(v.majorVersion).\(v.minorVersion) UPnP/1.0 DLNADOC/1.50 MinorDLNA/\(version)"
	}

	private static func describe(_ error: any Error, port: Int) -> String {
		if case let .posix(code)? = error as? NWError {
			if code == .EADDRINUSE { return String(localized: "Port \(String(port)) is already used by another app.") }
			if code == .EACCES { return String(localized: "Port \(String(port)) is not allowed.") }
		}
		return String(localized: "The server could not be started: \(String(describing: error))")
	}
}
