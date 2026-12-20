import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox

/// A decoded picture on its way to the encoder; VideoToolbox hands it over on one thread and takes it on another.
nonisolated private struct Decoded: @unchecked Sendable {
	var pts: CMTime
	var image: CVImageBuffer
}

/// Converts the video of a file to H.264 for clients that cannot play it: decode and encode in VideoToolbox, scaled to at most 1080p,
/// HDR mapped to SDR when asked.
nonisolated final class VideoTranscoder: @unchecked Sendable {
	enum Failure: Error { case status(OSStatus), unsupported }

	private(set) var output: MediaTrack
	private let input: MediaTrack
	private let sdr: Bool
	private var decoder: VTDecompressionSession?
	private var format: CMVideoFormatDescription?
	private var transfer: VTPixelTransferSession?
	private var encoder: VTCompressionSession?
	private var pool: CVPixelBufferPool?
	private let frames = Mutex<[Packet]>([])
	private var first = true
	/// Decoded pictures not yet handed to the encoder: they go out in presentation order, which not every decoder delivers.
	private let decoded = Mutex<[Decoded]>([])
	private static let reorderWindow = 8
	private let outWidth: Int, outHeight: Int
	private let trackIndex: Int
	private let annexB: Bool
	/// MPEG-4 and VP9 without a setup record: the decoder is made from the first picture.
	private let needsSample: Bool
	/// MPEG-4 Part 2 is decoded by the app itself.
	private let own: MPEG4VideoDecoder?
	private var ownScale: Int64 = 90_000
	private var avcC: [UInt8] = []
	private var firstDuration: Int64 = 3600
	private var encodedCount = 0

	/// nil for codecs VideoToolbox does not decode.
	init?(input: MediaTrack, trackIndex: Int, sdr: Bool) {
		guard DecoderFormats.decodes(input.codec), let w = input.width, let h = input.height, w > 0, h > 0 else { return nil }
		self.input = input
		self.sdr = sdr
		self.trackIndex = trackIndex
		annexB = input.inTransportForm && (input.codec == "h264" || input.codec == "hevc")
		needsSample = !annexB && DecoderFormats.needsSample(input)
		own = input.codec == "mpeg4" ? MPEG4VideoDecoder(track: input) : nil
		if input.codec == "mpeg4", own == nil { return nil }
		// At most 1080p, even sizes.
		let scale = min(1.0, 1920.0 / Double(w))
		outWidth = (Int(Double(w) * scale) + 1) & ~1
		outHeight = (Int(Double(h) * scale) + 1) & ~1
		var t = MediaTrack(id: input.id, kind: .video, codec: "h264")
		t.width = outWidth
		t.height = outHeight
		t.pixFmt = "yuv420p"
		t.timescale = 90_000
		t.language = input.language
		t.title = input.title
		output = t
		if own == nil, !annexB, !needsSample, !makeFormat(parameterSets: nil) { return nil }
		guard makeTransfer(), makeEncoder(), warmUp() else { return nil }
		if own == nil, !annexB, !needsSample, !makeDecoder() { return nil }
		var seen = output
		seen.codecPrivate = avcC
		output = seen
	}

	deinit {
		if let decoder { VTDecompressionSessionInvalidate(decoder) }
		if let encoder { VTCompressionSessionInvalidate(encoder) }
		if let transfer { VTPixelTransferSessionInvalidate(transfer) }
	}

	// MARK: Sessions

	private func makeFormat(parameterSets: [[UInt8]]?) -> Bool {
		var fd: CMVideoFormatDescription?
		var status: OSStatus = -1
		if let sets = parameterSets {
			let pointers = sets.map { set -> UnsafePointer<UInt8> in
				let p = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
				p.initialize(from: set, count: set.count)
				return UnsafePointer(p)
			}
			defer { pointers.forEach { $0.deallocate() } }
			let sizes = sets.map(\.count)
			status = input.codec == "h264"
				? CMVideoFormatDescriptionCreateFromH264ParameterSets(
					allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
					nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
				: CMVideoFormatDescriptionCreateFromHEVCParameterSets(
					allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
					nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
		} else {
			guard let description = DecoderFormats.description(input) else { return false }
			fd = description
			status = noErr
		}
		guard status == noErr, let fd else { return false }
		format = fd
		return true
	}

	private func makeDecoder() -> Bool {
		guard let format else { return false }
		var session: VTDecompressionSession?
		let spec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
		guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: spec, imageBufferAttributes: nil,
		                                   outputCallback: nil, decompressionSessionOut: &session) == noErr else { return false }
		decoder = session
		return true
	}

	private func makeTransfer() -> Bool {
		var session: VTPixelTransferSession?
		guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session else { return false }
		VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
		if sdr {
			VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
			VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
			VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
		}
		transfer = session
		let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferWidthKey: outWidth, kCVPixelBufferHeightKey: outHeight,
		             kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
		return CVPixelBufferPoolCreate(nil, nil, attrs, &pool) == noErr
	}

	private func makeEncoder() -> Bool {
		var session: VTCompressionSession?
		guard VTCompressionSessionCreate(allocator: nil, width: Int32(outWidth), height: Int32(outHeight), codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
		                                 imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
		                                 compressionSessionOut: &session) == noErr, let session else { return false }
		func set(_ key: CFString, _ value: CFTypeRef) { VTSessionSetProperty(session, key: key, value: value) }
		set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
		set(kVTCompressionPropertyKey_AverageBitRate, 10_000_000 as CFNumber)
		set(kVTCompressionPropertyKey_DataRateLimits, [15_000_000 / 8, 1] as CFArray)
		set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
		set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 2 as CFNumber)
		set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
		set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
		set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
		set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
		VTCompressionSessionPrepareToEncodeFrames(session)
		encoder = session
		return true
	}

	/// One black picture shows the encoder's parameter sets before the real stream starts; its output is dropped.
	private func warmUp() -> Bool {
		guard let pool, let encoder else { return false }
		var buffer: CVPixelBuffer?
		guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == noErr, let buffer else { return false }
		CVPixelBufferLockBaseAddress(buffer, [])
		for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
			if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) {
				memset(base, plane == 0 ? 16 : 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
			}
		}
		CVPixelBufferUnlockBaseAddress(buffer, [])
		VTCompressionSessionEncodeFrame(encoder, imageBuffer: buffer, presentationTimeStamp: CMTime(value: -90_000, timescale: 90_000), duration: CMTime(value: 3600, timescale: 90_000),
		                                frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
			guard let self, status == noErr, let sample else { return }
			self.collect(sample)
		}
		VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid)
		frames.withLock { $0.removeAll() }
		return !avcC.isEmpty
	}

	// MARK: Conversion

	/// Packets of the converted video for one packet of the source; the encoder holds some back.
	func convert(_ p: Packet, scale: Int64) throws -> [Packet] {
		if let own {
			ownScale = scale
			take(try own.decode(p), scale: scale)
			release(all: false)
			return drain()
		}
		var data = p.data
		if annexB {
			guard let converted = try annexBToLengthPrefixed(p.data) else { return [] }
			data = converted
		}
		if needsSample, decoder == nil {
			guard let description = DecoderFormats.description(input, sample: p.data) else { return [] }
			format = description
			guard makeDecoder() else { throw Failure.unsupported }
		}
		try decode(data, p, scale: scale)
		return drain()
	}

	private func take(_ pictures: [MPEG4VideoDecoder.Decoded], scale: Int64) {
		for d in pictures {
			let picture = Decoded(pts: CMTime(value: d.pts, timescale: Int32(scale)), image: d.image)
			decoded.withLock { $0.append(picture) }
		}
	}

	func finish() throws -> [Packet] {
		if let own { take(own.flush(), scale: ownScale) }
		if let decoder {
			VTDecompressionSessionFinishDelayedFrames(decoder)
			VTDecompressionSessionWaitForAsynchronousFrames(decoder)
		}
		release(all: true)
		if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) }
		return drain()
	}

	private func drain() -> [Packet] {
		frames.withLock { out in
			defer { out.removeAll() }
			return out
		}
	}

	private func decode(_ data: [UInt8], _ p: Packet, scale: Int64) throws {
		guard let decoder, let format else { return }
		var block: CMBlockBuffer?
		var status = CMBlockBufferCreateWithMemoryBlock(
			allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
			dataLength: data.count, flags: 0, blockBufferOut: &block)
		guard status == noErr, let block else { throw Failure.status(status) }
		status = data.withUnsafeBytes { raw in
			guard let base = raw.baseAddress else { return kCMBlockBufferStructureAllocationFailedErr }
			return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
		}
		guard status == noErr else { throw Failure.status(status) }
		var timing = CMSampleTimingInfo(duration: p.duration > 0 ? CMTime(value: p.duration, timescale: Int32(scale)) : .invalid,
		                                presentationTimeStamp: CMTime(value: p.pts, timescale: Int32(scale)), decodeTimeStamp: p.dts.map { CMTime(value: $0, timescale: Int32(scale)) } ?? .invalid)
		var size = data.count
		var sample: CMSampleBuffer?
		status = CMSampleBufferCreateReady(
			allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
			sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
		guard status == noErr, let sample else { throw Failure.status(status) }
		if p.duration > 0 { firstDuration = p.duration * 90_000 / scale }
		status = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [._EnableTemporalProcessing], infoFlagsOut: nil) { [weak self] status, _, image, pts, _ in
			guard let self, status == noErr, let image else { return }
			let picture = Decoded(pts: pts, image: image)
			self.decoded.withLock { $0.append(picture) }
		}
		guard status == noErr else { throw Failure.status(status) }
		VTDecompressionSessionWaitForAsynchronousFrames(decoder)
		release(all: false)
	}

	/// Sends the earliest pictures to the encoder, all of them at the end of the stream.
	private func release(all: Bool) {
		while true {
			let next: Decoded? = decoded.withLock { queue in
				guard queue.count > (all ? 0 : Self.reorderWindow), let i = queue.indices.min(by: { CMTimeCompare(queue[$0].pts, queue[$1].pts) < 0 }) else { return nil }
				return queue.remove(at: i)
			}
			guard let next else { return }
			encode(next.image, pts: next.pts)
		}
	}

	/// Scales and converts one decoded picture and hands it to the encoder.
	private func encode(_ image: CVImageBuffer, pts: CMTime) {
		guard let pool, let transfer, let encoder else { return }
		var buffer: CVPixelBuffer?
		guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == noErr, let buffer else { return }
		guard VTPixelTransferSessionTransferImage(transfer, from: image, to: buffer) == noErr else { return }
		let time = CMTime(value: pts.value * 90_000 / Int64(max(pts.timescale, 1)), timescale: 90_000)
		let properties = first ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
		first = false
		let duration = CMTime(value: firstDuration, timescale: 90_000)
		VTCompressionSessionEncodeFrame(encoder, imageBuffer: buffer, presentationTimeStamp: time, duration: duration, frameProperties: properties,
		                                infoFlagsOut: nil) { [weak self] status, _, sample in
			guard let self, status == noErr, let sample else { return }
			self.collect(sample)
		}
	}

	private func collect(_ sample: CMSampleBuffer) {
		guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
		var length = 0
		var pointer: UnsafeMutablePointer<CChar>?
		guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr, let pointer else { return }
		let data = Array(UnsafeBufferPointer(start: UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self), count: length))
		var key = true
		if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]], let first = attachments.first {
			key = !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
		}
		let pts = CMSampleBufferGetPresentationTimeStamp(sample), dts = CMSampleBufferGetDecodeTimeStamp(sample)
		let ticks = { (t: CMTime) -> Int64 in t.value * 90_000 / Int64(max(t.timescale, 1)) }
		if avcC.isEmpty, let fd = CMSampleBufferGetFormatDescription(sample),
		   let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any], let d = atoms["avcC"] as? Data {
			avcC = [UInt8](d)
		}
		let packet = Packet(track: trackIndex, data: data, pts: ticks(pts), dts: dts.isValid ? ticks(dts) : ticks(pts), duration: firstDuration, keyframe: key)
		frames.withLock { $0.append(packet) }
		encodedCount += 1
	}

	// MARK: Annex B input

	private var parameterSets: [UInt8: [UInt8]] = [:]

	/// Length-prefixed NAL units of an Annex B access unit; the decoder is created from the first parameter sets seen.
	private func annexBToLengthPrefixed(_ b: [UInt8]) throws -> [UInt8]? {
		let hevc = input.codec == "hevc"
		var nals: [(type: UInt8, range: Range<Int>)] = []
		var i = 0, start: Int?
		while i + 2 < b.count {
			if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
				if let s = start { nals.append((b[s], s..<trimmed(b, s, i))) }
				start = i + 3
				i += 3
			} else {
				i += 1
			}
		}
		if let s = start { nals.append((b[s], s..<b.count)) }
		var slices: [Range<Int>] = []
		for n in nals {
			let type = hevc ? Int(n.type >> 1) & 0x3F : Int(n.type & 0x1F)
			if hevc ? (32...34).contains(type) : (7...8).contains(type) {
				parameterSets[UInt8(type)] = Array(b[n.range])
			} else if !(hevc ? type == 35 : type == 9) {
				slices.append(n.range)
			}
		}
		if decoder == nil {
			let wanted: [UInt8] = hevc ? [32, 33, 34] : [7, 8]
			guard wanted.allSatisfy({ parameterSets[$0] != nil }), makeFormat(parameterSets: wanted.compactMap { parameterSets[$0] }), makeDecoder() else { return nil }
		}
		var out: [UInt8] = []
		for r in slices { out += [UInt8(r.count >> 24 & 0xFF), UInt8(r.count >> 16 & 0xFF), UInt8(r.count >> 8 & 0xFF), UInt8(r.count & 0xFF)] + b[r] }
		return out.isEmpty ? nil : out
	}

	private func trimmed(_ b: [UInt8], _ s: Int, _ end: Int) -> Int {
		var e = end
		while e > s, b[e - 1] == 0 { e -= 1 }
		return e
	}
}
