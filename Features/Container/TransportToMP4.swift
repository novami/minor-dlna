import Foundation

/// Packets of a source in the form MPEG-TS carries (Annex B video, AAC with ADTS headers) made into what MP4 stores.
nonisolated final class TransportToMP4: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let inner: PacketSource
	private var replay: [Packet]
	private var replayHead = 0
	private var queue: [Packet] = []
	private var queueHead = 0
	private let videoIndex: Int?, audioIndex: Int?
	private var audioNext: Int64?
	private var rate = 48_000

	/// Reads ahead to the parameter sets and the first ADTS header; throws when the codecs cannot be carried (HEVC from MPEG-TS).
	init(inner: PacketSource) throws {
		self.inner = inner
		var f = inner.file
		var seen: [Packet] = []
		var sps: [UInt8]?, pps: [UInt8]?, asc: [UInt8]?
		let v = f.firstVideo.flatMap { f.tracks[$0].inTransportForm ? $0 : nil }
		let a = f.firstAudio.flatMap { f.tracks[$0].inTransportForm ? $0 : nil }
		if let v, f.tracks[v].codec != "h264" { throw ContainerError.unsupported }
		if let a, f.tracks[a].codec != "aac" { throw ContainerError.unsupported }
		while (v != nil && (sps == nil || pps == nil)) || (a != nil && asc == nil), seen.count < 400, let p = try inner.next() {
			seen.append(p)
			if p.track == v {
				sps = sps ?? ElementaryParams.nalUnits(p.data, hevc: false, type: 7, limit: 1 << 16).first
				pps = pps ?? ElementaryParams.nalUnits(p.data, hevc: false, type: 8, limit: 1 << 16).first
			} else if p.track == a, p.data.count > 7 {
				asc = Self.specificConfig(p.data)
			}
		}
		if let v {
			guard let sps, let pps, sps.count > 3 else { throw ContainerError.unsupported }
			f.tracks[v].codecPrivate = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1, UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)] + sps + [1, UInt8(pps.count >> 8), UInt8(pps.count & 0xFF)] + pps
			f.tracks[v].inTransportForm = false
		}
		if let a {
			guard let asc else { throw ContainerError.unsupported }
			f.tracks[a].codecPrivate = asc
			f.tracks[a].inTransportForm = false
			rate = f.tracks[a].sampleRate ?? 48_000
		}
		file = f
		replay = seen
		videoIndex = v
		audioIndex = a
	}

	private static func specificConfig(_ b: [UInt8]) -> [UInt8]? {
		var i = 0
		while i + 7 < b.count {
			if b[i] == 0xFF, b[i + 1] & 0xF6 == 0xF0 {
				let v = (Int(b[i + 2] >> 6) + 1) << 11 | (Int(b[i + 2] >> 2) & 15) << 7 | (Int(b[i + 2] & 1) << 2 | Int(b[i + 3] >> 6)) << 3
				return [UInt8(v >> 8), UInt8(v & 0xFF)]
			}
			i += 1
		}
		return nil
	}

	func next() throws -> Packet? {
		while true {
			if queueHead < queue.count {
				defer { queueHead += 1 }
				return queue[queueHead]
			}
			queue.removeAll(keepingCapacity: true)
			queueHead = 0
			let p: Packet
			if replayHead < replay.count {
				p = replay[replayHead]
				replayHead += 1
			} else if let n = try inner.next() {
				p = n
			} else {
				return nil
			}
			if p.track == videoIndex {
				if let converted = Self.lengthPrefixed(p.data) {
					var q = p
					q.data = converted
					return q
				}
			} else if p.track == audioIndex {
				queue = splitADTS(p)
			} else {
				return p
			}
		}
	}

	/// Annex B units as length-prefixed NAL units, without the parameter sets and delimiters a sample entry holds.
	private static func lengthPrefixed(_ b: [UInt8]) -> [UInt8]? {
		var out: [UInt8] = []
		var i = 0, start: Int?
		func add(_ s: Int, _ e: Int) {
			var end = e
			while end > s, b[end - 1] == 0 { end -= 1 }
			let type = b[s] & 0x1F
			guard end > s, type != 9, type != 7, type != 8 else { return }
			out += [UInt8((end - s) >> 24 & 0xFF), UInt8((end - s) >> 16 & 0xFF), UInt8((end - s) >> 8 & 0xFF), UInt8((end - s) & 0xFF)] + b[s..<end]
		}
		while i + 2 < b.count {
			if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
				if let s = start { add(s, i) }
				start = i + 3
				i += 3
			} else {
				i += 1
			}
		}
		if let s = start { add(s, b.count) }
		return out.isEmpty ? nil : out
	}

	/// The frames of an ADTS packet without their headers, a frame after another from the packet's time.
	private func splitADTS(_ p: Packet) -> [Packet] {
		var out: [Packet] = []
		var i = 0
		var at = p.pts
		let step = Int64(1024) * 90_000 / Int64(max(rate, 1))
		while i + 7 <= p.data.count, p.data[i] == 0xFF, p.data[i + 1] & 0xF6 == 0xF0 {
			let length = Int(p.data[i + 3] & 3) << 11 | Int(p.data[i + 4]) << 3 | Int(p.data[i + 5] >> 5)
			let header = p.data[i + 1] & 1 == 0 ? 9 : 7
			guard length > header, i + length <= p.data.count else { break }
			out.append(Packet(track: p.track, data: Array(p.data[i + header..<i + length]), pts: at, dts: at, duration: step, keyframe: true))
			at += step
			i += length
		}
		return out
	}

	func seek(to seconds: Double) throws -> Double {
		replayHead = replay.count
		queue = []
		queueHead = 0
		return try inner.seek(to: seconds)
	}
}
