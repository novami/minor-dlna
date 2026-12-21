import Foundation

/// Everything the reader knows about the samples of one track.
nonisolated struct Samples {
	var offset: [Int64] = []
	var size: [Int32] = []
	var dts: [Int64] = []
	var cto: [Int32] = []
	/// Indices of sync samples, nil when every sample is one.
	var sync: [Int]?
	var shift: Int64 = 0
	var isEmpty: Bool { offset.isEmpty }
	var count: Int { offset.count }

	func pts(_ i: Int) -> Int64 { dts[i] + Int64(cto[i]) - shift }
	func isSync(_ i: Int) -> Bool { sync.map { $0.binarySearchContains(i) } ?? true }
}

/// Packets of a file whose samples are listed in tables (MP4, AVI): read in the order of their decode times.
nonisolated final class SampleReader: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let src: ByteSource
	private var samples: [Samples]
	private var cursor: [Int]
	private var cache: [UInt8] = []
	private var cacheStart: Int64 = 0

	init(src: ByteSource, file: MediaFile, samples: [Samples]) throws {
		self.src = src
		self.file = file
		self.samples = samples
		cursor = Array(repeating: 0, count: samples.count)
		guard samples.contains(where: { !$0.isEmpty }) else { throw ContainerError.invalid("no samples") }
	}

	/// End of the last sample of any track, in milliseconds.
	var durationMs: Int? {
		let ends = samples.enumerated().compactMap { t, s -> Double? in
			guard let last = s.dts.last, !file.tracks[t].attachedPicture else { return nil }
			let step = s.dts.count > 1 ? last - s.dts[s.dts.count - 2] : 0
			return Double(last + step - s.shift) / Double(file.tracks[t].timescale)
		}
		return ends.max().map { Int($0 * 1000) }
	}

	// MARK: Reading

	private func bytes(_ offset: Int64, _ count: Int) throws -> [UInt8] {
		guard count >= 0, count <= ByteSource.maxRead else { throw ContainerError.invalid("sample too large") }
		if offset >= cacheStart, offset + Int64(count) <= cacheStart + Int64(cache.count) {
			let s = Int(offset - cacheStart)
			return Array(cache[s..<s + count])
		}
		cache = try src.read(offset, max(count, 1 << 20))
		cacheStart = offset
		guard cache.count >= count else { throw ContainerError.truncated }
		return Array(cache[0..<count])
	}

	func next() throws -> Packet? {
		// The track whose next sample is due first.
		var best: (track: Int, time: Double)?
		for (t, s) in samples.enumerated() where cursor[t] < s.count && !file.tracks[t].attachedPicture {
			let time = Double(s.dts[cursor[t]] - s.shift) / Double(file.tracks[t].timescale)
			if best == nil || time < best?.time ?? 0 { best = (t, time) }
		}
		guard let (t, _) = best else { return nil }
		let s = samples[t], i = cursor[t]
		cursor[t] += 1
		let next = i + 1 < s.count ? s.dts[i + 1] - s.dts[i] : (i > 0 ? s.dts[i] - s.dts[i - 1] : 0)
		return Packet(track: t, data: try bytes(s.offset[i], Int(s.size[i])), pts: s.pts(i), dts: s.dts[i] - s.shift, duration: next, keyframe: s.isSync(i))
	}

	func seek(to seconds: Double) throws -> Double {
		let video = file.firstVideo
		var start = seconds
		if seconds <= 0 {
			cursor = Array(repeating: 0, count: samples.count)
			return 0
		}
		if let v = video, !samples[v].isEmpty {
			let s = samples[v]
			let target = Int64(seconds * Double(file.tracks[v].timescale))
			// Last sync sample presented at or before the time.
			var key = 0
			if let sync = s.sync {
				key = sync.last { s.pts($0) <= target } ?? sync.first ?? 0
			} else {
				key = (0..<s.count).last { s.pts($0) <= target } ?? 0
			}
			start = Double(s.pts(key)) / Double(file.tracks[v].timescale)
			cursor[v] = key
		}
		for (t, s) in samples.enumerated() where t != video {
			let ticks = Int64(start * Double(file.tracks[t].timescale))
			cursor[t] = s.dts.indices.first { s.pts($0) >= ticks } ?? s.count
		}
		return start
	}
}

nonisolated private extension Array where Element == Int {
	func binarySearchContains(_ x: Int) -> Bool {
		var lo = 0, hi = count
		while lo < hi {
			let mid = (lo + hi) / 2
			if self[mid] < x { lo = mid + 1 } else { hi = mid }
		}
		return lo < count && self[lo] == x
	}
}
