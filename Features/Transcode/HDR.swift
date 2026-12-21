import Foundation

/// The dynamic range of a video.
nonisolated struct HDR: Sendable, Equatable {
	/// "smpte2084" (PQ), "arib-std-b67" (HLG) or nil for SDR.
	var transfer: String?
	/// Dolby Vision profile, 0 without it.
	var dvProfile = 0

	/// Dolby Vision profile 5 has no usable picture without DV processing: tone mapping or a player that
	/// ignores the DV metadata shows it green and purple.
	var isDV5: Bool { dvProfile == 5 }

	/// From what the container says about its first video track. HDR10 and HLG are PQ and HLG transfer
	/// characteristics, 16 and 18 of ITU-T H.273.
	init(_ file: MediaFile) {
		guard let v = file.firstVideo.map({ file.tracks[$0] }) else { return }
		dvProfile = v.dolbyVisionProfile
		switch v.colour?.transfer {
		case 16: transfer = "smpte2084"
		case 18: transfer = "arib-std-b67"
		default: break
		}
		if isDV5 { transfer = "smpte2084" }
	}

	init(transfer: String? = nil, dvProfile: Int = 0) {
		self.transfer = transfer
		self.dvProfile = dvProfile
	}
}

nonisolated extension Transcoder {
	/// The dynamic range of the file, read by the app's own container readers.
	func probeHDR(_ path: String) async -> HDR {
		guard let file = try? MediaProbe.probe(path: path) else { return HDR() }
		return HDR(file)
	}
}
