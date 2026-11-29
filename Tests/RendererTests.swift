import Foundation
import Synchronization
import XCTest
@testable import MinorDLNA

final class RendererTests: XCTestCase {
	func testRendererDescriptionAndSOAP() throws {
		let xml = """
		<root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceType>urn:schemas-upnp-org:device:Basic:1</deviceType><UDN>uuid:root</UDN>
		<deviceList><device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><friendlyName> [LG] webOS TV </friendlyName>
		<manufacturer>LG Electronics</manufacturer><modelName>OLED55C2</modelName><UDN>uuid:tv</UDN><serviceList>
		<service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType><controlURL>/rc</controlURL></service>
		<service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>upnp/avt</controlURL></service>
		</serviceList></device></deviceList></device></root>
		"""
		let r = try XCTUnwrap(UPnPClient.parseDescription(Data(xml.utf8), location: URL(string: "http://192.168.1.11:1234/desc/d.xml")!))
		XCTAssertTrue(r.udn == "uuid:tv" && r.name == "[LG] webOS TV" && r.ip == "192.168.1.11")
		XCTAssertTrue(r.avTransport == "http://192.168.1.11:1234/desc/upnp/avt" && r.renderingControl == "http://192.168.1.11:1234/rc")

		// A description may not send the server anywhere else.
		let elsewhere = xml.replacingOccurrences(of: "upnp/avt", with: "http://192.168.1.99/avt")
		XCTAssertNil(UPnPClient.parseDescription(Data(elsewhere.utf8), location: URL(string: "http://192.168.1.11:1234/desc/d.xml")!))
		XCTAssertFalse(UPnPClient.isDevice(URL(string: "http://93.184.216.34/d.xml")!))
		XCTAssertFalse(UPnPClient.isDevice(URL(string: "file:///etc/passwd")!))

		let fault = #"<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><s:Fault><faultstring>UPnPError</faultstring><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>711</errorCode><errorDescription>Illegal seek target</errorDescription></UPnPError></detail></s:Fault></s:Body></s:Envelope>"#
		XCTAssertTrue(UPnPClient.parseResponse(Data(fault.utf8)).1?.code == 711)
		XCTAssertTrue(UPnPClient.parseTime("1:02:03.500") == 3_723_500 && UPnPClient.parseTime("NOT_IMPLEMENTED") == nil)
		XCTAssertTrue(UPnPClient.formatTime(3_723_500) == "1:02:03")
	}

	func testPlayOnTV() async throws {
		let dir = FileManager.default.temporaryDirectory.appending(path: "minordlna-\(UUID())")
		defer { try? FileManager.default.removeItem(at: dir) }
		let root = dir.appending(path: "Seriály/Show/Season 1")
		try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		for name in ["01 První.mkv", "02 Druhý.mkv"] { try Data([0]).write(to: root.appending(path: name)) }
		let lib = Library(name: "Seriály", paths: [dir.appending(path: "Seriály").path(percentEncoded: false)
				.replacingOccurrences(of: #"/$"#, with: "", options: .regularExpression)])
		let store = try Store(url: dir.appending(path: "index.sqlite"))
		let libs = try store.syncLibraries([lib]).map { IndexedLibrary(id: $0.value, library: lib) }
		LibraryScanner(store: store, libraries: libs) { _ in }.scanAll(force: true)
		let cat = LibraryCatalog(db: store.reader, libraries: libs)
		let season = try XCTUnwrap(try cat.children("Cshows/shows", start: 0, count: 0).objects.first).id + "/1"
		let eps = try cat.children(season, start: 0, count: 0).objects
		XCTAssertTrue(cat.nextEpisode(eps[0].id)?.id == eps[1].id && cat.nextEpisode(eps[1].id) == nil)
		XCTAssertTrue(cat.search("PRVNI").map(\.id) == [eps[0].id] && cat.search("show").first?.isContainer == true)

		struct FakeTV { var state = "NO_MEDIA_PRESENT", uri = "", pos = "0:00:00", uris: [String] = [], seeks: [String] = [] }
		let tv = Mutex(FakeTV())
		let router = Router()
		router.get("/d.xml") { _ in
			.text("""
			<root><device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType><friendlyName>TV</friendlyName><UDN>uuid:tv</UDN>
			<serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/avt</controlURL></service></serviceList>
			</device></root>
			""", type: "text/xml")
		}
		router.post("/avt") { req in
			let call = try XCTUnwrap(SOAP.parse(req.body, soapAction: req.headers[.soapAction]))
			let out: KeyValuePairs<String, String> = tv.withLock { t in
				switch call.action {
				case "SetAVTransportURI": t.uri = call.args["CurrentURI"] ?? ""; t.uris.append(t.uri); t.state = "STOPPED"
				case "Play": t.state = "PLAYING"
				case "Stop": t.state = "STOPPED"
				case "Seek": t.seeks.append(call.args["Target"] ?? "")
				default: break
				}
				return call.action == "GetTransportInfo" ? ["CurrentTransportState": t.state]
					: call.action == "GetPositionInfo" ? ["RelTime": t.pos, "TrackDuration": "0:45:00", "TrackURI": t.uri] : [:]
			}
			return .text(SOAP.response(action: call.action, serviceType: UPnPClient.avTransport, args: out), type: "text/xml")
		}
		let (port, stop) = try await serve(router)
		defer { stop() }
		do {
			try store.saveRenderer(Renderer(udn: "uuid:tv", name: "TV", maker: "", model: "", location: "http://localhost:\(port)/d.xml",
			                                ip: "127.0.0.1", mac: ""))
			let c = TVController(store: store, catalog: cat, port: 8200, profiles: ClientProfiles(dts: false), transcode: false,
			                     pollEvery: .milliseconds(50)) {}
			func until(_ what: String, _ cond: @Sendable () async -> Bool) async throws {
				for _ in 0..<100 where !(await cond()) { try await Task.sleep(for: .milliseconds(50)) }
				let st = await c.status()
				let ok = await cond()
				XCTAssertTrue(ok, "\(what) \(String(describing: st))")
			}

			try await c.play(udn: "uuid:tv", id: eps[0].id, fromMs: 65000)
			try await until("playing") { await c.status()?.state == .playing && !tv.withLock(\.seeks).isEmpty }
			XCTAssertTrue(tv.withLock(\.seeks) == ["0:01:05"])
			XCTAssertTrue(tv.withLock(\.uris).first?.hasSuffix(DIDL.mediaPath(eps[0])) == true)

			// Played to the end: it counts as watched, and the next episode follows only when that is switched on.
			func playToEnd() async throws {
				tv.withLock { $0.pos = "0:44:50" }
				try await until("near the end") { await c.status()?.positionMs == 2_690_000 }
				tv.withLock { $0.pos = "0:00:00"; $0.state = "STOPPED" }
			}
			try await playToEnd()
			try await until("stopped") { await c.status()?.state == .stopped }
			XCTAssertTrue(tv.withLock(\.uris).count == 1)
			XCTAssertTrue(try cat.metadata(eps[0].id).watched)

			await c.setAutoNext(true)
			try await c.play(udn: "uuid:tv", id: eps[0].id, fromMs: 0)
			try await until("playing again") { await c.status()?.state == .playing }
			try await playToEnd()
			try await until("next episode") { tv.withLock(\.uris).count == 3 }
			do { let ok = await c.status()?.itemID == eps[1].id; XCTAssertTrue(ok) }

			tv.withLock { $0.pos = "0:10:00"; $0.state = "PLAYING" }
			try await until("second playing") { await c.status()?.positionMs == 600_000 }
			tv.withLock { $0.pos = "0:10:01" } // not polled yet: stop asks the TV itself
			try await c.command(.stop)
			do { let ok = await c.status()?.state == .stopped; XCTAssertTrue(ok) }
			XCTAssertTrue(try cat.metadata(eps[1].id).positionMs == 601_000)
		}
	}
}

/// A fake TV: the controller loads an episode, saves the position, and goes on to the next one at the end.
