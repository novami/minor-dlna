import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The small picture of a started video with a red bar at the bottom. TVs draw no progress of DLNA items themselves.
nonisolated enum ProgressArt {
	/// The bar moves by 2 %. Every step has its own URL, as TVs keep pictures they have seen.
	static let steps = 50

	/// Nil for a video that was not started.
	static func path(_ o: CatalogObject) -> String? {
		guard o.format?.kind == .video, o.positionMs > 0, let d = o.durationMs, d > 0, let n = Int64(o.id.dropFirst()) else { return nil }
		let step = Int((Double(o.positionMs) / Double(d) * Double(steps)).rounded())
		return "/progress/\(n)/\(min(max(step, 1), steps)).jpg"
	}

	static func step(_ file: String) -> Int? {
		guard file.hasSuffix(".jpg"), let n = Int(file.dropLast(4)), (1...steps).contains(n) else { return nil }
		return n
	}

	static func draw(_ url: URL, step: Int) -> Data? {
		guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
		      let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
		                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
		let w = Double(image.width), h = Double(image.height)
		ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
		let bar = CGRect(x: 0, y: 0, width: w, height: max(5, (min(w, h) * 0.06).rounded()))
		ctx.setFillColor(CGColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 0.85))
		ctx.fill(bar)
		ctx.setFillColor(CGColor(red: 0.9, green: 0.05, blue: 0.1, alpha: 1))
		ctx.fill(CGRect(x: 0, y: 0, width: (w * Double(step) / Double(steps)).rounded(), height: bar.height))
		let data = NSMutableData()
		guard let result = ctx.makeImage(),
		      let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
		CGImageDestinationAddImage(out, result, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
		return CGImageDestinationFinalize(out) ? data as Data : nil
	}
}
