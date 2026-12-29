import Foundation
import Network
import Synchronization

/// HTTP/1.1 server on Network.framework: keep-alive, bounded heads and bodies, timeouts, streamed bodies.
/// Only clients on private networks are served.
nonisolated final class HTTPServer: Sendable {
	/// How long clients may take; a stalled one must not keep its connection for ever.
	struct Limits: Sendable {
		var connections = 128
		/// The whole head, or the whole body, of one request.
		var request: Duration = .seconds(20)
		/// Between requests on a kept-alive connection.
		var idle: Duration = .seconds(60)
		/// One piece of a response; generous, as a paused TV stops reading.
		var send: Duration = .seconds(1800)
	}

	let port: Int
	let serverName: String
	let handler: @Sendable (HTTPRequest) async -> HTTPResponse
	let chunkSize = 256 * 1024
	let limits: Limits
	private let open = Mutex(0)

	init(port: Int, serverName: String, limits: Limits = Limits(), handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) {
		self.port = port
		self.limits = limits
		self.serverName = serverName
		self.handler = handler
	}

	/// Listens until the calling task is cancelled. `onReady` fires once the port is bound.
	func run(onReady: @escaping @Sendable () -> Void) async throws {
		guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw HTTPServerError.invalidPort }
		let failure = FailureBox()
		let listener = try NetworkListener(using: .parameters { TCP().noDelay(true) }.localPort(p).localEndpointReuseAllowed(true))
			.onStateUpdate { _, state in
				switch state {
				case .ready: onReady()
				case let .failed(error): failure.set(error)
				default: break
				}
			}
		do {
			try await listener.run { [self] connection in await serve(connection) }
		} catch {
			throw failure.get() ?? error
		}
		if let error = failure.get() { throw error }
	}

	// MARK: Connection

	private func serve(_ c: NetworkConnection<TCP>) async {
		// NetworkListener.newConnectionLimit counts every connection ever accepted, so the cap is kept here.
		let free = open.withLock { n in
			guard n < limits.connections else { return false }
			n += 1
			return true
		}
		guard free else {
			try? await send(c, HTTPResponse(status: .serviceUnavailable), head: false, keepAlive: false, http11: true)
			return
		}
		defer { open.withLock { $0 -= 1 } }
		let ip = Self.address(c.remoteEndpoint)
		guard AccessPolicy.allows(ip), !AccessPolicy.isTunnel(Self.address(c.localEndpoint)) else {
			try? await send(c, HTTPResponse(status: .forbidden), head: false, keepAlive: false, http11: true)
			return
		}
		var buffer = Data()
		var first = true
		while !Task.isCancelled {
			let head: HTTPParser.Head
			do {
				switch try await readHead(c, &buffer, timeout: first ? limits.request : limits.idle) {
				case .closed: return
				case let .invalid(status):
					try? await send(c, HTTPResponse(status: status), head: false, keepAlive: false, http11: true)
					return
				case let .head(h): head = h
				}
			} catch { return }
			first = false
			guard AccessPolicy.allowsHost(head.headers[.host]) else {
				try? await send(c, HTTPResponse(status: .forbidden), head: false, keepAlive: false, http11: true)
				return
			}
			var request = HTTPRequest(method: head.method, path: head.path, query: head.query, headers: head.headers, remoteIP: ip)
			if head.contentLength > 0 {
				guard let body = try? await readBody(c, &buffer, length: head.contentLength) else { return }
				request.body = body
			}
			let response = await handler(request)
			let keep = !head.close
			do {
				try await send(c, response, head: head.method == .head, keepAlive: keep, http11: head.http11)
			} catch {
				AppLog.server.debug("client gone: \(error, privacy: .public)")
				return
			}
			if !keep { return }
		}
	}

	private enum HeadResult {
		case head(HTTPParser.Head)
		case invalid(HTTPStatus)
		case closed
	}

	private func readHead(_ c: NetworkConnection<TCP>, _ buffer: inout Data, timeout: Duration) async throws -> HeadResult {
		var deadline = ContinuousClock.now + timeout
		var started = false
		while true {
			switch HTTPParser.parseHead(buffer) {
			case let .head(head, consumed):
				buffer.removeFirst(consumed)
				return .head(head)
			case let .invalid(status): return .invalid(status)
			case .needMore:
				// Once a request begins, it has to arrive whole in time, however slowly its bytes trickle in.
				if !started, !buffer.isEmpty {
					started = true
					deadline = min(deadline, .now + limits.request)
				}
				guard let chunk = try await receive(c, until: deadline), !chunk.isEmpty else { return .closed }
				buffer.append(chunk)
			}
		}
	}

	private func readBody(_ c: NetworkConnection<TCP>, _ buffer: inout Data, length: Int) async throws -> Data {
		let deadline = ContinuousClock.now + limits.request
		while buffer.count < length {
			guard let chunk = try await receive(c, until: deadline), !chunk.isEmpty else { throw HTTPServerError.closed }
			buffer.append(chunk)
		}
		let body = buffer.prefix(length)
		buffer.removeFirst(length)
		return Data(body)
	}

	/// nil once the deadline passed.
	private func receive(_ c: NetworkConnection<TCP>, until deadline: ContinuousClock.Instant) async throws -> Data? {
		try await withThrowingTaskGroup(of: Data?.self) { group in
			group.addTask { try await c.receive(atLeast: 1, atMost: 64 * 1024).content }
			group.addTask {
				try await Task.sleep(until: deadline, clock: .continuous)
				return nil
			}
			defer { group.cancelAll() }
			guard let first = try await group.next() else { return nil }
			return first
		}
	}

	/// Sends, giving up on a client that stopped reading or left. macOS 26 may leave a send to a closed connection waiting,
	/// so nothing here depends on its end.
	private func transmit(_ c: NetworkConnection<TCP>, _ data: Data, end: Bool = false) async throws {
		let limit = limits.send
		let (results, result) = AsyncThrowingStream<Void, any Error>.makeStream()
		let sending = Task {
			do {
				try await c.send(data, endOfStream: end)
				result.yield()
			} catch {
				result.finish(throwing: error)
			}
		}
		let watching = Task {
			let deadline = ContinuousClock.now + limit
			while ContinuousClock.now < deadline {
				try await Task.sleep(until: min(deadline, .now + .seconds(2)), clock: .continuous)
				switch c.state {
				case .failed, .cancelled: return result.finish(throwing: HTTPServerError.closed)
				default: break
				}
			}
			result.finish(throwing: HTTPServerError.stalled)
		}
		defer {
			sending.cancel()
			watching.cancel()
		}
		var iterator = results.makeAsyncIterator()
		guard try await iterator.next() != nil else { throw CancellationError() }
	}

	// MARK: Response

	private func send(_ c: NetworkConnection<TCP>, _ response: HTTPResponse, head headOnly: Bool, keepAlive: Bool, http11: Bool) async throws {
		var headers = response.headers
		headers[.connection] = keepAlive ? "keep-alive" : "close"
		headers[HTTPHeaderName("Server")] = serverName
		headers[HTTPHeaderName("Date")] = httpDate.string(from: Date())
		let chunked: Bool
		switch response.body {
		case let .data(d):
			chunked = false
			headers[.contentLength] = String(d.count)
		case let .file(_, _, length):
			chunked = false
			headers[.contentLength] = String(length)
		case .empty:
			chunked = false
			if headers[.contentLength] == nil { headers[.contentLength] = "0" }
		case .stream:
			chunked = http11
			if http11 { headers[HTTPHeaderName("Transfer-Encoding")] = "chunked" } else { headers[.connection] = "close" }
		}
		defer { response.transfer?.ended() } // also when the client is gone before the headers
		var text = "HTTP/1.1 \(response.status.code) \(response.status.reason)\r\n"
		for f in headers.fields { text += "\(f.name.name): \(Self.clean(f.value))\r\n" }
		try await transmit(c, Data((text + "\r\n").utf8))
		if headOnly { return }
		let awake: SleepGuard.Hold? = if case .empty = response.body { nil } else if case .data = response.body { nil } else { SleepGuard.shared.hold() }
		defer { withExtendedLifetime(awake) {} }
		switch response.body {
		case .empty: break
		case let .data(d): try await transmit(c, d)
		case let .file(path, offset, length): try await sendFile(c, path: path, offset: offset, length: length, transfer: response.transfer)
		case let .stream(produce):
			let writer = BodyWriter { data in
				if chunked {
					var frame = Data(String(data.count, radix: 16).utf8 + [13, 10])
					frame.append(data)
					frame.append(contentsOf: [13, 10])
					try await self.transmit(c, frame)
				} else {
					try await self.transmit(c, data)
				}
				response.transfer?.sent(data.count)
			}
			try await produce(writer)
			if chunked { try await transmit(c, Data("0\r\n\r\n".utf8)) }
			if !keepAlive || !chunked { try await transmit(c, Data(), end: true) }
		}
	}

	private func sendFile(_ c: NetworkConnection<TCP>, path: String, offset: Int64, length: Int64, transfer: (any TransferObserver)?) async throws {
		guard length > 0 else { return }
		let fh = try FileHandle(forReadingFrom: URL(filePath: path))
		defer { try? fh.close() }
		try fh.seek(toOffset: UInt64(offset))
		var left = length
		while left > 0 {
			let n = Int(min(Int64(chunkSize), left))
			let chunk = try await Self.read(fh, n)
			guard !chunk.isEmpty else { throw HTTPServerError.closed } // the file shrank
			left -= Int64(chunk.count)
			try await transmit(c, chunk)
			transfer?.sent(chunk.count)
		}
	}

	/// Reads off the cooperative pool, so a slow network volume cannot stall other work.
	private static func read(_ fh: FileHandle, _ n: Int) async throws -> Data {
		try await withCheckedThrowingContinuation { cont in
			DispatchQueue.global(qos: .userInitiated).async {
				cont.resume(with: Result { try fh.read(upToCount: n) ?? Data() })
			}
		}
	}

	/// A header value cannot carry line breaks.
	private static func clean(_ v: String) -> String { v.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "") }

	private static func address(_ endpoint: NWEndpoint?) -> String {
		guard case let .hostPort(host, _)? = endpoint else { return "" }
		let s: String
		switch host {
		case let .ipv4(a): s = "\(a)"
		case let .ipv6(a): s = "\(a)"
		case let .name(n, _): s = n
		@unknown default: s = ""
		}
		return String(s.split(separator: "%").first ?? "")
	}
}

nonisolated enum HTTPServerError: Error {
	case invalidPort, closed, stalled
}

private nonisolated final class FailureBox: @unchecked Sendable {
	private let lock = NSLock()
	private var error: NWError?
	func set(_ e: NWError) { lock.withLock { error = e } }
	func get() -> NWError? { lock.withLock { error } }
}
