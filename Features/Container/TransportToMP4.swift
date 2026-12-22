import Foundation

/// Packets of a source in the form MPEG-TS carries (Annex B video, AAC with ADTS headers) made into what MP4 stores.
nonisolated final class TransportToMP4: PacketSource, @unchecked Sendable {
	let file: MediaFile
	private let inner: PacketSource
	/// Packets read ahead in the initialiser.
	private var replay = PacketQueue()
	private var queue = PacketQueue()
	private let videoIndex: Int?, audioIndex: Int?
	private let hevc: Bool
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
				// The configuration records state their lengths in 16 bits.
				func find(_ type: Int) -> [UInt8]? { ElementaryParams.nalUnit(p.data, hevc: hevc, type: type, limit: 0xFFFF) }
				if hevc { vps = vps ?? find(32) }
				sps = sps ?? find(hevc ? 33 : 7)
				pps = pps ?? find(hevc ? 34 : 8)
			} else if adts, p.track == a, asc == nil {
				asc = ADTSHeader.first(in: p.data)?.specificConfig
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
		replay.append(contentsOf: seen)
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
		r.skipSubLayers(subLayers)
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

	func next() throws -> Packet? {
		while true {
			if let p = queue.pop() { return p }
			let p: Packet
			if let seen = replay.pop() {
				p = seen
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
				queue.append(contentsOf: splitADTS(p))
			} else {
				return p
			}
		}
	}

	/// Annex B units as length-prefixed NAL units, without the parameter sets and delimiters a sample entry holds.
	private static func lengthPrefixed(_ b: [UInt8], hevc: Bool) -> [UInt8]? {
		let units = Bitstream.annexBUnits(b).filter { !(hevc ? 32...35 : 7...9).contains(Bitstream.nalType(b[$0.lowerBound], hevc: hevc)) }
		return units.isEmpty ? nil : Bitstream.lengthPrefixed(units, of: b)
	}

	/// The frames of an ADTS packet without their headers, a frame after another from the packet's time.
	private func splitADTS(_ p: Packet) -> [Packet] {
		var out: [Packet] = []
		var i = 0
		var at = p.pts
		let step = Int64(1024) * 90_000 / Int64(max(rate, 1))
		while let h = ADTSHeader(p.data, at: i), h.length > h.headerLength, i + h.length <= p.data.count {
			out.append(Packet(track: p.track, data: Array(p.data[i + h.headerLength..<i + h.length]), pts: at, dts: at, duration: step, keyframe: true))
			at += step
			i += h.length
		}
		return out
	}

	func seek(to seconds: Double) throws -> Double {
		replay.removeAll()
		queue.removeAll()
		return try inner.seek(to: seconds)
	}
}
