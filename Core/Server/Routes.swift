import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

/// The HTTP routes of one server configuration: UPnP, media files and the web.
nonisolated struct Routes: Sendable {
	let config: ServerConfig
	let catalog: LibraryCatalog
	let store: Store
	let cds: Eventer
	let cms: Eventer
	let icons: [Int: Data]
	let thumbnails = Thumbnails()
	let transcoder: Transcoder
	let profiles: ClientProfiles
	let web: WebRoutes
	/// Set before the server starts; nil when metadata is off.
	var meta: MetadataService?
	let tv: TVController
	/// Tells the TVs that what they show of the library is out of date.
	let contentChanged: @Sendable () -> Void
	let tracker: PlaybackTracker
	/// In the address of a file the web player plays, which tells its position itself.
	static let webMark = "?web=1"

	init(config: ServerConfig, store: Store, libraries: [IndexedLibrary], web access: WebAccess = WebAccess()) {
		self.config = config
		self.store = store
		transcoder = Transcoder(maxSessions: config.transcode.maxSessions)
		profiles = ClientProfiles(dts: config.transcode.dts, chosen: config.transcode.clients)
		catalog = LibraryCatalog(db: store.reader, libraries: libraries, videoArt: true)
		let cds = Eventer { [("SystemUpdateID", String(store.updateID())), ("ContainerUpdateIDs", "")] }
		self.cds = cds
		let changed = { @Sendable in
			_ = try? store.bumpUpdateID()
			Task { await cds.notifyAll() }
		}
		contentChanged = changed
		let followed = Mutex<PlaybackTracker?>(nil)
		tracker = PlaybackTracker { video, position, stopped in
			do {
				try store.savePosition(path: video.path, positionMs: Int(position * 1000), durationMs: Int(video.duration * 1000))
			} catch {
				AppLog.server.warning("save position: \(error, privacy: .public)")
			}
			// A seek ends a stream too, the TV reads its menu again only after the end.
			guard stopped else { return }
			Task {
				try? await Task.sleep(for: .seconds(3))
				if followed.withLock({ $0 })?.isActive(video) != true { changed() }
			}
		}
		followed.withLock { [tracker] in $0 = tracker }
		tv = TVController(store: store, catalog: catalog, port: config.port, profiles: profiles, transcode: true,
		                  autoNext: config.autoNextEpisode, onProgress: changed)
		cms = Eventer { [("SourceProtocolInfo", MediaFormat.sourceProtocolInfo), ("SinkProtocolInfo", ""), ("CurrentConnectionIDs", "0")] }
		icons = config.iconURL.map(Self.renderIcons) ?? [:]
		let state = { @Sendable [config, store] in
			let counts = store.counts()
			return WebRoutes.WebState(name: config.name, version: config.version, libraries: libraries.map {
				.init(name: $0.library.name, items: counts[$0.id]?.items ?? 0)
			})
		}
		web = WebRoutes(access: access, catalog: catalog, tv: tv, store: store, transcoder: transcoder,
		                hls: HLSSessions(transcoder: transcoder), positionSaved: changed, state: state)
	}

	func router() -> Router {
		let r = Router()
		r.get("/description.xml") { _ in
			xml(Descriptions.device(name: config.name, version: config.version, uuid: config.uuid.uuidString.lowercased()))
		}
		r.get("/cds.xml") { _ in xml(Descriptions.cds) }
		r.get("/cms.xml") { _ in xml(Descriptions.cms) }
		r.post("/cds/control") { req in control(req, serviceType: Descriptions.cdsType, handler: cdsAction) }
		r.post("/cms/control") { req in control(req, serviceType: Descriptions.cmsType, handler: cmsAction) }
		for (path, ev) in [("/cds/event", cds), ("/cms/event", cms)] {
			r.on(.subscribe, path) { req in await subscribe(req, ev) }
			r.on(.unsubscribe, path) { req in HTTPResponse(status: await ev.unsubscribe(sid: req.headers[.sid]) ? .ok : .preconditionFailed) }
		}
		r.get("/icon/:size") { req in
			guard let size = Int((req.parameters["size"] ?? "").replacingOccurrences(of: ".png", with: "")), let png = icons[size] else {
				return HTTPResponse(status: .notFound)
			}
			return HTTPResponse(status: .ok, headers: [.contentType: "image/png"], body: .data(png))
		}
		for method in [HTTPMethod.get, .head] {
			r.on(method, "/media/:token") { req in await media(req) }
			r.on(method, "/transcode/:item/:file") { req in await transcode(req) }
			r.on(method, "/subs/:file") { req in subtitles(req) }
			r.on(method, "/poster/:meta/:size") { req in poster(req) }
			r.on(method, "/thumb/:item/:size") { req in await thumb(req) }
			r.on(method, "/progress/:item/:step") { req in await progress(req) }
			r.on(method, "/folder/:id/tn.jpg") { req in await folder(req) }
		}
		web.register(r)
		return r
	}

	// MARK: SOAP

	/// Who is asking: the server address as the client sees it, and what it plays (nil: no transcoding).
	struct Client {
		var baseURL: String
		var profile: Profile?
		var ip: String
	}

	private typealias Action = @Sendable (SOAP.Call, Client) throws(UPnPError) -> KeyValuePairs<String, String>

	private func client(_ req: HTTPRequest) -> Client {
		let baseURL = "http://" + (req.authority ?? "localhost:\(config.port)")
		// Older Sony TVs name themselves only in X-AV-Client-Info.
		let ident = (req.headers[.userAgent] ?? "") + " " + (req.headers[.avClientInfo] ?? "")
		return Client(baseURL: baseURL, profile: profiles.profile(ip: req.remoteIP, ident: ident), ip: req.remoteIP)
	}

	private func control(_ req: HTTPRequest, serviceType: String, handler: Action) -> HTTPResponse {
		guard let call = SOAP.parse(req.body, soapAction: req.headers[.soapAction]) else {
			return fault(.invalidArgs)
		}
		do {
			let out = try handler(call, client(req))
			var r = xml(SOAP.response(action: call.action, serviceType: serviceType, args: out))
			r.headers[.ext] = ""
			return r
		} catch {
			AppLog.server.debug("soap fault \(call.action, privacy: .public): \(error.code)")
			return fault(error)
		}
	}

	private func cdsAction(_ call: SOAP.Call, client: Client) throws(UPnPError) -> KeyValuePairs<String, String> {
		switch call.action {
		case "Browse":
			let id = call.args["ObjectID"] ?? ""
			guard let start = Int(call.args["StartingIndex"].nonEmpty ?? "0"), let count = Int(call.args["RequestedCount"].nonEmpty ?? "0"),
			      start >= 0, count >= 0 else { throw .invalidArgs }
			let objs: [CatalogObject], total: Int
			switch call.args["BrowseFlag"] {
			case "BrowseMetadata": (objs, total) = ([try catalog.metadata(id)], 1)
			case "BrowseDirectChildren": (objs, total) = try catalog.children(id, start: start, count: count)
			default: throw .invalidArgs
			}
			return ["Result": DIDL.render(objs, baseURL: client.baseURL, profile: client.profile), "NumberReturned": String(objs.count),
			        "TotalMatches": String(total), "UpdateID": String(store.updateID())]
		case "GetSearchCapabilities": return ["SearchCaps": ""]
		case "GetSortCapabilities": return ["SortCaps": "dc:title"]
		case "GetSystemUpdateID": return ["Id": String(store.updateID())]
		case "X_GetFeatureList": // Samsung asks where its basic view should start
			return ["FeatureList": Self.featureList]
		case "X_SetBookmark": // Samsung reports where the viewer stopped
			guard let sec = Int(call.args["PosSecond"]?.trimmingCharacters(in: .whitespaces) ?? ""), (0...1_000_000).contains(sec),
			      let id = call.args["ObjectID"], id.first == "I" else { throw .invalidArgs }
			guard let path = catalog.media(id.dropFirst())?.indexPath else { throw .noSuchObject }
			tracker.ignore(client: client.ip)
			try? store.savePosition(path: path, positionMs: sec * 1000, durationMs: 0)
			return [:]
		default: throw .invalidAction
		}
	}

	private static let featureList = """
		<?xml version="1.0" encoding="UTF-8"?><Features xmlns="urn:schemas-upnp-org:av:avs" \
		xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:schemaLocation="urn:schemas-upnp-org:av:avs http://www.upnp.org/schemas/av/avs.xsd">\
		<Feature name="samsung.com_BASICVIEW" version="1">\
		<container id="0" type="object.item.audioItem"/><container id="0" type="object.item.videoItem"/><container id="0" type="object.item.imageItem"/>\
		</Feature></Features>
		"""

	private func cmsAction(_ call: SOAP.Call, client _: Client) throws(UPnPError) -> KeyValuePairs<String, String> {
		switch call.action {
		case "GetProtocolInfo": return ["Source": MediaFormat.sourceProtocolInfo, "Sink": ""]
		case "GetCurrentConnectionIDs": return ["ConnectionIDs": "0"]
		case "GetCurrentConnectionInfo":
			guard call.args["ConnectionID"] == "0" else { throw UPnPError(code: 706, description: "Invalid connection reference") }
			return ["RcsID": "-1", "AVTransportID": "-1", "ProtocolInfo": "", "PeerConnectionManager": "",
			        "PeerConnectionID": "-1", "Direction": "Output", "Status": "OK"]
		default: throw .invalidAction
		}
	}

	private func subscribe(_ req: HTTPRequest, _ ev: Eventer) async -> HTTPResponse {
		let outcome = await ev.subscribe(remoteIP: req.remoteIP, sid: req.headers[.sid], nt: req.headers[.nt],
		                                 callback: req.headers[.callback], timeout: req.headers[.timeout])
		guard case let .ok(sid, timeout) = outcome else { return HTTPResponse(status: .preconditionFailed) }
		return HTTPResponse(status: .ok, headers: [.sid: sid, .timeout: "Second-\(timeout)"])
	}

	// MARK: Media

	/// Originals are served with Range, so TVs can seek; the catalog only hands out files inside the libraries.
	private func media(_ req: HTTPRequest) async -> HTTPResponse {
		guard let obj = catalog.media(Substring(req.parameters["token"] ?? "")), let path = obj.path, let format = obj.format else {
			return HTTPResponse(status: .notFound)
		}
		var h: HTTPHeaders = [.contentType: format.mime, .acceptRanges: "bytes"]
		let mode = req.headers[.transferMode]
		h[.transferMode] = ["Streaming", "Interactive", "Background"].contains(mode ?? "") ? mode : format.transferMode
		if req.headers[.getContentFeatures] == "1" { h[.contentFeatures] = format.contentFeatures }
		if let m = obj.modified { h[.lastModified] = httpDate.string(from: m) }
		captions(obj, req, &h)

		var status = HTTPStatus.ok
		var range: ClosedRange<Int64> = 0...max(obj.size - 1, 0)
		if let header = req.headers[.range] {
			guard let r = ByteRange.parse(header, size: obj.size) else {
				h[.contentRange] = "bytes */\(obj.size)"
				return HTTPResponse(status: .rangeNotSatisfiable, headers: h)
			}
			range = r
			status = .partialContent
			h[.contentRange] = "bytes \(r.lowerBound)-\(r.upperBound)/\(obj.size)"
		}
		let length = obj.size == 0 ? 0 : range.upperBound - range.lowerBound + 1
		h[.contentLength] = String(length)
		if req.method == .head || length == 0 { return HTTPResponse(status: status, headers: h) }
		AppLog.server.info("stream \(obj.title, privacy: .private) range \(req.headers[.range] ?? "-", privacy: .public)")
		var response = HTTPResponse(status: status, headers: h, body: .file(path: path, offset: range.lowerBound, length: length))
		if let video = await followed(obj, req) {
			let perByte = video.duration / Double(obj.size)
			response.transfer = tracker.begin(video, from: Double(range.lowerBound) * perByte, secondsPerByte: perByte)
		}
		return response
	}

	/// A video the TV plays from its own menu. What is sent to it from here and the web player tell their position.
	private func followed(_ o: CatalogObject, _ req: HTTPRequest) async -> PlaybackTracker.Video? {
		guard o.format?.kind == .video, let d = o.durationMs, d > 0, let path = o.indexPath, req.query["web"] == nil,
		      !(await tv.isPlaying(path, on: req.remoteIP)) else { return nil }
		return .init(client: req.remoteIP, path: path, duration: Double(d) / 1000)
	}

	/// Announces external subtitles to the TV player.
	private func captions(_ o: CatalogObject, _ req: HTTPRequest, _ h: inout HTTPHeaders) {
		guard o.subtitle != nil, let n = Int64(o.id.dropFirst()) else { return }
		h[.captionInfo] = "http://" + (req.authority ?? "localhost:\(config.port)") + Subtitles.path(item: n)
	}

	private func subtitles(_ req: HTTPRequest) -> HTTPResponse {
		let name = req.parameters["file"] ?? ""
		guard name.hasSuffix(".srt"), let obj = catalog.media(Substring(name.dropLast(4))), let path = obj.subtitle,
		      let srt = Subtitles.read(path) else { return HTTPResponse(status: .notFound) }
		let data = Subtitles.utf8(srt)
		let h: HTTPHeaders = [.contentType: "text/srt; charset=utf-8", .contentLength: String(data.count)]
		if req.method == .head { return HTTPResponse(status: .ok, headers: h) }
		return HTTPResponse(status: .ok, headers: h, body: .data(data))
	}

	private func transcode(_ req: HTTPRequest) async -> HTTPResponse {
		let file = req.parameters["file"] ?? ""
		guard let plan = Plan(key: file.prefix { $0 != "." }),
		      let item = req.parameters["item"], Int64(item) != nil, let obj = catalog.media(Substring(item)),
		      let path = obj.path, let kind = obj.format?.kind, kind == .video || kind == .audio,
		      plan.video == nil || kind == .video else { return HTTPResponse(status: .notFound) }

		var h: HTTPHeaders = [.contentType: plan.mime, .transferMode: "Streaming"]
		if req.headers[.getContentFeatures] == "1" { h[.contentFeatures] = Plan.contentFeatures }
		captions(obj, req, &h)
		var start = 0.0
		let dur = Double(obj.durationMs ?? 0) / 1000
		var seekTo: Double?
		// A live conversion cannot use Range, so the TV seeks by time: the stream restarts at the asked position.
		if let tsr = req.headers[.timeSeekRange] {
			guard let from = Transcoder.parseNPT(tsr), dur <= 0 || from < dur else { return HTTPResponse(status: .rangeNotSatisfiable, headers: h) }
			start = from
			seekTo = from
		}
		// The app's own readers and muxers do all of it: copying, converting audio and video, FLAC for music.
		var native: NativeRemux?
		if plan.video == .copy || plan.video == .h264, [.copy, .aac, .ac3, nil].contains(plan.audio) {
			native = await NativeRemux.open(path: path, start: start, video: plan.video, audio: plan.audio)
		} else if plan.video == nil, plan.audio == .flac {
			native = await NativeRemux.open(path: path, start: start, kind: .flac)
		}
		guard let native else { return HTTPResponse.text("Tento formát nelze převést.", status: .unsupportedMediaType, headers: h) }
		start = native.start
		if seekTo != nil, dur > 0 { h[.timeSeekRange] = String(format: "npt=%.3f-%.3f/%.3f", start, dur, dur) }
		if req.method == .head { return HTTPResponse(status: .ok, headers: h) }
		guard let lease = await transcoder.acquire() else {
			AppLog.server.warning("transcode refused, all sessions busy")
			return HTTPResponse.text("Všechny převody jsou obsazené, zkuste to za chvíli.", status: .serviceUnavailable)
		}
		let session = TranscodeSession(title: obj.title, client: req.remoteIP, plan: plan.key)
		var response = HTTPResponse(status: .ok, headers: h, body: .stream { [transcoder] writer in
			try await transcoder.stream(native: native, session: session, lease: lease, to: writer)
		})
		if let video = await followed(obj, req) { response.transfer = tracker.begin(video, from: start, secondsPerByte: nil) }
		return response
	}

	private func poster(_ req: HTTPRequest) -> HTTPResponse {
		let name = (req.parameters["size"] ?? "").replacingOccurrences(of: ".jpg", with: "")
		guard let meta, let id = Int64(req.parameters["meta"] ?? ""), ["tn", "sm"].contains(name), let size = RenditionSize.named(name) else {
			return HTTPResponse(status: .notFound)
		}
		return jpeg(meta.posterFile(id, name), size, req)
	}

	private func thumb(_ req: HTTPRequest) async -> HTTPResponse {
		guard let size = RenditionSize.named((req.parameters["size"] ?? "").replacingOccurrences(of: ".jpg", with: "")),
		      let obj = catalog.media(Substring(req.parameters["item"] ?? "")),
		      let url = await thumbnails.get(obj, size) else { return HTTPResponse(status: .notFound) }
		return jpeg(url, size, req)
	}

	/// The poster or the frame of a started video with a bar.
	private func progress(_ req: HTTPRequest) async -> HTTPResponse {
		guard let size = RenditionSize.named("tn"), let step = ProgressArt.step(req.parameters["step"] ?? ""),
		      let obj = catalog.media(Substring(req.parameters["item"] ?? "")) else { return HTTPResponse(status: .notFound) }
		var picture = obj.poster.flatMap { meta?.posterFile($0, size.name) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
		if picture == nil { picture = await thumbnails.get(obj, size) }
		guard let picture, let data = ProgressArt.draw(picture, step: step) else { return HTTPResponse(status: .notFound) }
		return drawn(data, size, req, maxAge: 86400)
	}

	/// A folder's collage. It changes with the library, so clients keep it only for a while.
	private func folder(_ req: HTTPRequest) async -> HTTPResponse {
		guard let size = RenditionSize.named("tn"), let id = FolderArt.id(req.parameters["id"] ?? ""),
		      let pictures = try? catalog.pictures(id) else { return HTTPResponse(status: .notFound) }
		var files: [URL] = []
		for p in pictures where files.count < FolderArt.cells {
			if let url = p.poster.flatMap({ meta?.posterFile($0, size.name) }), FileManager.default.fileExists(atPath: url.path) {
				files.append(url)
			} else if let obj = catalog.media(Substring(String(p.item))), let url = await thumbnails.get(obj, size) {
				files.append(url)
			}
		}
		guard let data = FolderArt.collage(files, size) else { return HTTPResponse(status: .notFound) }
		return drawn(data, size, req, maxAge: 600)
	}

	private func drawn(_ data: Data, _ size: RenditionSize, _ req: HTTPRequest, maxAge: Int) -> HTTPResponse {
		var h: HTTPHeaders = [.contentType: "image/jpeg", .cacheControl: "max-age=\(maxAge)", .contentLength: String(data.count), .transferMode: "Interactive"]
		if req.headers[.getContentFeatures] == "1" { h[.contentFeatures] = size.contentFeatures }
		return HTTPResponse(status: .ok, headers: h, body: req.method == .head ? .empty : .data(data))
	}

	/// A cached rendition; the cache lives outside the libraries and is addressed by id only.
	private func jpeg(_ url: URL, _ size: RenditionSize, _ req: HTTPRequest) -> HTTPResponse {
		guard let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) else {
			return HTTPResponse(status: .notFound)
		}
		var h: HTTPHeaders = [.contentType: "image/jpeg", .cacheControl: "max-age=86400", .contentLength: String(bytes), .transferMode: "Interactive"]
		if req.headers[.getContentFeatures] == "1" { h[.contentFeatures] = size.contentFeatures }
		if req.method == .head { return HTTPResponse(status: .ok, headers: h) }
		return HTTPResponse(status: .ok, headers: h, body: .file(path: url.path, offset: 0, length: Int64(bytes)))
	}

	// MARK: -

	private static func renderIcons(from url: URL) -> [Int: Data] {
		guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [:] }
		var out: [Int: Data] = [:]
		for size in [48, 120, 256] {
			let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size]
			let largest = (0..<CGImageSourceGetCount(src)).max { a, b in
				pixelWidth(src, a) < pixelWidth(src, b)
			} ?? 0
			guard let img = CGImageSourceCreateThumbnailAtIndex(src, largest, opts as CFDictionary) else { continue }
			let data = NSMutableData()
			guard let dst = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { continue }
			CGImageDestinationAddImage(dst, img, nil)
			if CGImageDestinationFinalize(dst) { out[size] = data as Data }
		}
		return out
	}

	private static func pixelWidth(_ src: CGImageSource, _ i: Int) -> Int {
		(CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int ?? 0
	}
}

nonisolated private func xml(_ s: String) -> HTTPResponse {
	.text(s, type: #"text/xml; charset="utf-8""#)
}

nonisolated private func fault(_ e: UPnPError) -> HTTPResponse {
	.text(SOAP.fault(e), type: #"text/xml; charset="utf-8""#, status: .internalServerError)
}

nonisolated extension Optional where Wrapped == String {
	var nonEmpty: String? {
		guard let s = self?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
		return s
	}
}
