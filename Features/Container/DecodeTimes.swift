import Foundation

/// Decode times for a video stream whose container stores only presentation times (Matroska).
///
/// A stream that shows frames before ones decoded earlier (B-frames) is decoded `depth` frames ahead of what it
/// shows: the decode time of frame j is the j-th earliest presentation time shifted back by that depth, which keeps
/// the decode times increasing and never later than the presentation time.
nonisolated struct DecodeTimes<Item> {
	private var collected: [(item: Item, pts: Int64)] = []
	private var started = false
	private var depth = 0
	private var step: Int64 = 3600
	private var count = 0
	/// Presentation times of the frames seen, minus those already used as decode times.
	private var pending: [Int64] = []
	private var held: [(item: Item, pts: Int64)] = []
	private var lastDTS: Int64?
	/// Frames looked at to find the depth.
	private static var probe: Int { 96 }

	/// Frames that are ready, in decode order, with their presentation and decode times.
	mutating func add(_ item: Item, pts: Int64) -> [(Item, Int64, Int64)] {
		guard started else {
			collected.append((item, pts))
			return collected.count >= Self.probe ? start() : []
		}
		return process(item, pts)
	}

	/// What is left at the end of the stream.
	mutating func finish() -> [(Item, Int64, Int64)] {
		var out = started ? [] : start()
		// A stream shorter than its depth: the earliest times stand in for the missing ones.
		let first = pending.first ?? 0
		for (k, h) in held.enumerated() { out.append(clamp(h.item, h.pts, first - Int64(held.count - k) * step)) }
		held = []
		return out
	}

	private mutating func start() -> [(Item, Int64, Int64)] {
		started = true
		let pts = collected.map(\.pts)
		// The most frames shown before one that was decoded earlier.
		var d = 0
		for j in pts.indices {
			var n = 0
			for k in (j + 1)..<pts.count where pts[k] < pts[j] { n += 1 }
			d = max(d, n)
		}
		depth = min(d, 16)
		let sorted = pts.sorted()
		if let smallest = zip(sorted, sorted.dropFirst()).map({ $1 - $0 }).filter({ $0 > 0 }).min() { step = smallest }
		let all = collected
		collected = []
		return all.flatMap { process($0.item, $0.pts) }
	}

	private mutating func process(_ item: Item, _ pts: Int64) -> [(Item, Int64, Int64)] {
		let at = pending.firstIndex { $0 > pts } ?? pending.count
		pending.insert(pts, at: at)
		count += 1
		if count <= depth {
			held.append((item, pts))
			return []
		}
		var out: [(Item, Int64, Int64)] = []
		if !held.isEmpty {
			let first = pending[0]
			for (k, h) in held.enumerated() { out.append(clamp(h.item, h.pts, first - Int64(depth - k) * step)) }
			held = []
		}
		out.append(clamp(item, pts, pending.removeFirst()))
		return out
	}

	private mutating func clamp(_ item: Item, _ pts: Int64, _ dts: Int64) -> (Item, Int64, Int64) {
		var d = min(dts, pts)
		if let l = lastDTS, d <= l { d = l + 1 }
		lastDTS = d
		return (item, pts, d)
	}
}
