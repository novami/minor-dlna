import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import VideoToolbox

/// One picture of a video file for thumbnails: the first picture at or after a time, decoded by VideoToolbox.
nonisolated enum FrameGrabber {
	/// nil when the file or its codec is not one the app decodes itself.
	static func picture(path: String, at seconds: Double) -> CGImage? {
		guard var reader = try? MediaProbe.reader(path: path), let v = reader.file.firstVideo else { return nil }
		// H.264 and HEVC from MPEG-TS come in Annex B form, which a decoder takes as length-prefixed units with the parameter sets aside.
		if reader.file.tracks[v].inTransportForm, ["h264", "hevc"].contains(reader.file.tracks[v].codec) {
			guard let wrapped = try? TransportToMP4(inner: reader, videoOnly: true) else { return nil }
			reader = wrapped
		}
		let track = reader.file.tracks[v]
		guard let format = formatDescription(track) else { return nil }
		_ = try? reader.seek(to: seconds)
		var session: VTDecompressionSession?
		guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: nil,
		                                   outputCallback: nil, decompressionSessionOut: &session) == noErr, let session else { return nil }
		defer { VTDecompressionSessionInvalidate(session) }
		let found = Mutex<[Decoded]>([])
		var fed = 0
		while found.withLock({ $0.isEmpty }), fed < 120, let p = try? reader.next() {
			guard p.track == v, let sample = sampleBuffer(p, track: track, format: format) else { continue }
			fed += 1
			VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
				if status == noErr, let image { found.withLock { $0.append(Decoded(image: image)) } }
			}
			VTDecompressionSessionWaitForAsynchronousFrames(session)
		}
		if found.withLock({ $0.isEmpty }) {
			VTDecompressionSessionFinishDelayedFrames(session)
			VTDecompressionSessionWaitForAsynchronousFrames(session)
		}
		guard let image = found.withLock({ $0.first?.image }) else { return nil }
		var cg: CGImage?
		VTCreateCGImageFromCVPixelBuffer(image, options: nil, imageOut: &cg)
		return cg
	}

	/// The picture scaled to fit the box and written as JPEG; false when it could not be done.
	static func writeThumbnail(_ image: CGImage, width: Int, height: Int, to url: URL) -> Bool {
		let scale = min(Double(width) / Double(image.width), Double(height) / Double(image.height), 1)
		let w = max(Int(Double(image.width) * scale), 1), h = max(Int(Double(image.height) * scale), 1)
		guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
		                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
		ctx.interpolationQuality = .high
		ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
		guard let scaled = ctx.makeImage(), let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
		CGImageDestinationAddImage(out, scaled, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
		return CGImageDestinationFinalize(out)
	}

	private struct Decoded: @unchecked Sendable { var image: CVImageBuffer }

	private static func formatDescription(_ t: MediaTrack) -> CMVideoFormatDescription? {
		let codec: [String: CMVideoCodecType] = [
			"h264": kCMVideoCodecType_H264, "hevc": kCMVideoCodecType_HEVC, "mpeg2video": kCMVideoCodecType_MPEG2Video,
			"mpeg1video": kCMVideoCodecType_MPEG1Video, "h263": kCMVideoCodecType_H263, "mjpeg": kCMVideoCodecType_JPEG, "prores": kCMVideoCodecType_AppleProRes422,
		]
		guard let type = codec[t.codec], let w = t.width, let h = t.height else { return nil }
		var extensions: CFDictionary?
		if !t.codecPrivate.isEmpty, t.codec == "h264" || t.codec == "hevc" {
			let atoms = [t.codec == "h264" ? "avcC" : "hvcC": Data(t.codecPrivate)] as CFDictionary
			extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms] as CFDictionary
		} else if t.codec == "h264" || t.codec == "hevc" {
			return nil
		}
		var fd: CMVideoFormatDescription?
		guard CMVideoFormatDescriptionCreate(allocator: nil, codecType: type, width: Int32(w), height: Int32(h), extensions: extensions, formatDescriptionOut: &fd) == noErr else { return nil }
		return fd
	}

	private static func sampleBuffer(_ p: Packet, track: MediaTrack, format: CMVideoFormatDescription) -> CMSampleBuffer? {
		var block: CMBlockBuffer?
		guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: p.data.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
		                                         dataLength: p.data.count, flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
		let copied = p.data.withUnsafeBytes { raw -> OSStatus in
			guard let base = raw.baseAddress else { return -1 }
			return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: p.data.count)
		}
		guard copied == noErr else { return nil }
		var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: p.pts, timescale: Int32(track.timescale)), decodeTimeStamp: .invalid)
		var size = p.data.count
		var sample: CMSampleBuffer?
		guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
		                                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
		return sample
	}
}
