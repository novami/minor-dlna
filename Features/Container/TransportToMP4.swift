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
	private let hevc: Bool
	private var audioNext: Int64?
	private var rate = 48_000

	/// Reads ahead to the parameter sets and the first ADTS header; throws when the codecs cannot be carried.
	/// With `videoOnly` the audio is left as it is.
	init(inner: PacketSource, videoOnly: Bool = false) throws {
		self.inner = inner
		var f = inner.file
		var seen: [Packet] = []
		var sps: [UInt8]?, pps: [UInt8]?, asc: [UInt8]?
		let v = f.firstVideo.flatMap { f.tracks[$0].inTransportForm ? $0 : nil }
		let a = videoOnly ? nil : f.firstAudio.flatMap { f.tracks[$0].inTransportForm ? $0 : nil }
		if let v, f.tracks[v].codec != "h264", f.tracks[v].codec != "hevc" { throw ContainerError.unsupported }
		let hevc = v.map { f.tracks[$0].codec == "hevc" } ?? false
		var vps: [UInt8]?
		if let a, f.tracks[a].codec != "aac", f.tracks[a].codec != "mp3" { throw ContainerError.unsupported }
		let adts = a.map { f.tracks[$0].codec == "aac" } ?? false
		while (v != nil && (sps == nil || pps == nil || (hevc && vps == nil))) || (adts && asc == nil), seen.count < 400, let p = try inner.next() {
			seen.append(p)
			if p.track == v {
				vps = vps ?? ElementaryParams.nalUnits(p.data, hevc: true, type: 32, limit: 1 << 16).first
				sps = sps ?? ElementaryParams.nalUnits(p.data, hevc: hevc, type: hevc ? 33 : 7, limit: 1 << 16).first
				pps = pps ?? ElementaryParams.nalUnits(p.data, hevc: hevc, type: hevc ? 34 : 8, limit: 1 << 16).first
			} else if adts, p.track == a, p.data.count > 7 {
				asc = Self.specificConfig(p.data)
			}
		}
		if let v {
			guard let sps, let pps, sps.count > 3 else { throw ContainerError.unsupported }
			if hevc {
				guard let vps, let config = Self.hvcC(vps: vps, sps: sps, pps: pps) else { throw ContainerError.unsupported }
				f.tracks[v].codecPrivate = config
			} else {
				f.tracks[v].codecPrivate = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1, UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)] + sps + [1, UInt8(pps.count >> 8), UInt8(pps.count & 0xFF)] + pps
			}
			f.tracks[v].inTransportForm = false
		}
		if let a {
			if adts {
				guard let asc else { throw ContainerError.unsupported }
				f.tracks[a].codecPrivate = asc
			}
			f.tracks[a].inTransportForm = false
			rate = f.tracks[a].sampleRate ?? 48_000
		}
		file = f
		replay = seen
		videoIndex = v
		audioIndex = adts ? a : nil
		self.hevc = hevc
	}

	/// The HEVC decoder configuration record from the parameter sets of the stream.
	private static func hvcC(vps: [UInt8], sps: [UInt8], pps: [UInt8]) -> [UInt8]? {
		guard sps.count > 16 else { return nil }
		var r = BitReader(nal: Array(sps.dropFirst(2)))
		_ = r.bits(4)
		let subLayers = r.bits(3), nested = r.bits(1)
		var general: [UInt8] = []
		for _ in 0..<12 { general.append(UInt8(r.bits(8))) }
		var profilePresent: [Bool] = [], levelPresent: [Bool] = []
		for _ in 0..<subLayers {
			profilePresent.append(r.bits(1) == 1)
			levelPresent.append(r.bits(1) == 1)
		}
		if subLayers > 0 { for _ in subLayers..<8 { _ = r.bits(2) } }
		for i in 0..<subLayers {
			if profilePresent[i] { for _ in 0..<11 { _ = r.bits(8) } }
			if levelPresent[i] { _ = r.bits(8) }
		}
		_ = r.ue()
		let chroma = r.ue()
		if chroma == 3 { _ = r.bits(1) }
		_ = r.ue()
		_ = r.ue()
		if r.bits(1) == 1 { for _ in 0..<4 { _ = r.ue() } }
		let luma = r.ue(), chromaDepth = r.ue()
		guard chroma <= 3, luma <= 8, chromaDepth <= 8 else { return nil }
		var out: [UInt8] = [1] + general
		out += [0xF0, 0, 0xFC, UInt8(0xFC | chroma), UInt8(0xF8 | luma), UInt8(0xF8 | chromaDepth), 0, 0]
		out += [UInt8(min(subLayers + 1, 7) << 3 | nested << 2 | 3), 3]
		for (type, nal) in [(32, vps), (33, sps), (34, pps)] {
			out += [UInt8(0x80 | type), 0, 1, UInt8(nal.count >> 8), UInt8(nal.count & 0xFF)] + nal
		}
		return out
	}

	private static func specificConfig(_ b: [UInt8]) -> [UInt8]? {
		var i = 0
		while i + 7 < b.count {
			if b[i] == 0xFF, b[i + 1] & 0xF6 == 0xF0 {
				let third = Int(b[i + 2]), fourth = Int(b[i + 3])
				let type: Int = (third >> 6) + 1
				let rate: Int = third >> 2 & 15
				let channels: Int = (third & 1) << 2 | fourth >> 6
				let v: Int = type << 11 | rate << 7 | channels << 3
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
				if let converted = Self.lengthPrefixed(p.data, hevc: hevc) {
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
	private static func lengthPrefixed(_ b: [UInt8], hevc: Bool) -> [UInt8]? {
		var out: [UInt8] = []
		var i = 0, start: Int?
		func add(_ s: Int, _ e: Int) {
			var end = e
			while end > s, b[end - 1] == 0 { end -= 1 }
			guard end > s else { return }
			if hevc {
				guard !(32...35).contains(Int(b[s] >> 1) & 0x3F) else { return }
			} else {
				let type = b[s] & 0x1F
				guard type != 9, type != 7, type != 8 else { return }
			}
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
