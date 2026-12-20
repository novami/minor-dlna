import Foundation

/// Hands out the packets of the chosen tracks in decode order, with times in 90 kHz ticks that start at zero.
nonisolated final class Interleaver {
	struct Item {
		/// Position in the chosen tracks.
		var stream: Int
		var packet: Packet
		var pts: Int64
		var dts: Int64
	}

	let source: PacketSource
	/// Indices into the file's tracks.
	let tracks: [Int]
	private var queues: [[Item]]
	private var heads: [Int]
	private var finished = false
	private var decode = DecodeTimes<Packet>()
	private var offset: Int64?
	private var queued = 0
	/// Beyond this much buffered data a silent track no longer holds the others back.
	private static let maxQueued = 32 << 20

	init(source: PacketSource, tracks: [Int]) {
		self.source = source
		self.tracks = tracks
		queues = Array(repeating: [], count: tracks.count)
		heads = Array(repeating: 0, count: tracks.count)
	}

	private func head(_ s: Int) -> Item? { heads[s] < queues[s].count ? queues[s][heads[s]] : nil }

	/// The item with the earliest decode time, once every track has shown what comes next.
	func next() throws -> Item? {
		while true {
			let ready = (0..<tracks.count).map { head($0) }
			if finished || ready.allSatisfy({ $0 != nil }) || queued > Self.maxQueued {
				guard let best = ready.enumerated().compactMap({ i, h in h.map { (i, $0) } }).min(by: { $0.1.dts < $1.1.dts }) else { return nil }
				if offset == nil { offset = -(ready.compactMap { $0?.dts }.min() ?? 0) }
				// The slot stays until the queue is trimmed, but not the bytes in it.
				queues[best.0][heads[best.0]].packet.data = []
				heads[best.0] += 1
				queued -= best.1.packet.data.count
				if heads[best.0] > 4096 {
					queues[best.0].removeFirst(heads[best.0])
					heads[best.0] = 0
				}
				var item = best.1
				item.pts += offset ?? 0
				item.dts += offset ?? 0
				return item
			}
			try pump()
		}
	}

	/// Reads one more packet from the file.
	private func pump() throws {
		guard let p = try source.next() else {
			finished = true
			for (q, pts, dts) in decode.finish() { enqueue(0, q, pts: pts, dts: dts) }
			return
		}
		guard let s = tracks.firstIndex(of: p.track) else { return }
		let track = source.file.tracks[p.track]
		let scale = Int64(track.timescale)
		func ticks(_ t: Int64) -> Int64 { (t * 90_000 + (t < 0 ? -scale / 2 : scale / 2)) / scale }
		let pts = ticks(p.pts)
		if track.kind == .video {
			if let d = p.dts {
				enqueue(s, p, pts: pts, dts: ticks(d))
			} else {
				for (q, qpts, qdts) in decode.add(p, pts: pts) { enqueue(s, q, pts: qpts, dts: qdts) }
			}
		} else {
			enqueue(s, p, pts: pts, dts: pts)
		}
	}

	private func enqueue(_ s: Int, _ p: Packet, pts: Int64, dts: Int64) {
		queues[s].append(Item(stream: s, packet: p, pts: pts, dts: dts))
		queued += p.data.count
	}
}
