import Foundation

/// Arithmetic on the times a file states. They may be nonsense, so results saturate where plain operators would trap.
nonisolated enum MediaTime {
	/// Far beyond any real time, with room left to add such times and to multiply them by a small count.
	static let limit: Int64 = 1 << 56

	static func clamp(_ t: Int64) -> Int64 { min(max(t, -limit), limit) }
	static func clamp(_ t: UInt64) -> Int64 { Int64(min(t, UInt64(limit))) }

	/// `t` ticks of a clock with `from` ticks per second in ticks of a clock with `to`, rounded to the nearest.
	static func rescale(_ t: Int64, from: Int64, to: Int64) -> Int64 {
		let from = max(from, 1)
		let (product, overflow) = t.multipliedReportingOverflow(by: to)
		guard !overflow, product.magnitude < 1 << 62, from < 1 << 62 else { return ticks(Double(t) / Double(from), Double(to)) }
		return clamp((product + (product < 0 ? -from / 2 : from / 2)) / from)
	}

	/// Whole ticks of a time in seconds, 0 for NaN.
	static func ticks(_ seconds: Double, _ perSecond: Double) -> Int64 {
		let v = seconds * perSecond
		return v.isNaN ? 0 : Int64(min(max(v, -Double(limit)), Double(limit)))
	}

	/// `count` steps of `step` ticks.
	static func steps(_ count: Int64, _ step: Int64) -> Int64 {
		let (product, overflow) = count.multipliedReportingOverflow(by: step)
		return overflow ? limit : clamp(product)
	}
}

nonisolated extension MediaTrack {
	/// Nominal length of one frame in ticks of the track, 0 when the container states none.
	var frameTicks: Int64 { defaultDuration.map { MediaTime.rescale($0, from: 1_000_000_000, to: Int64(timescale)) } ?? 0 }
}

nonisolated extension MediaFile {
	/// Drops what no real file states, so that the code working with the values needs no checks of its own.
	func validated() -> MediaFile {
		func valid(_ v: Int?, _ range: ClosedRange<Int>) -> Int? { v.flatMap { range.contains($0) ? $0 : nil } }
		var f = self
		f.durationMs = valid(durationMs, 1...Int(MediaTime.limit))
		f.bitrate = valid(bitrate, 1...Int(MediaTime.limit))
		for i in f.tracks.indices {
			f.tracks[i].width = valid(tracks[i].width, 1...65_535)
			f.tracks[i].height = valid(tracks[i].height, 1...65_535)
			f.tracks[i].channels = valid(tracks[i].channels, 1...255)
			f.tracks[i].sampleRate = valid(tracks[i].sampleRate, 1...10_000_000)
			f.tracks[i].timescale = min(max(tracks[i].timescale, 1), Int(Int32.max))
			// An hour for one frame.
			f.tracks[i].defaultDuration = tracks[i].defaultDuration.flatMap { (1...3_600_000_000_000).contains($0) ? $0 : nil }
		}
		return f
	}
}
