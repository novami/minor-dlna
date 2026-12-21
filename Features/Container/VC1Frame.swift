import Foundation

/// A decoded picture: macroblock aligned planes with the motion data later pictures refer to.
nonisolated final class VC1Frame {
	let mbWidth: Int
	let mbHeight: Int
	/// Size of the picture to show, within the macroblock aligned planes.
	let width: Int
	let height: Int
	@exclusivity(unchecked) var y: [UInt8]
	@exclusivity(unchecked) var u: [UInt8]
	@exclusivity(unchecked) var v: [UInt8]
	/// Quarter sample motion vectors per luma block, 0 for intra blocks.
	@exclusivity(unchecked) var motionX: [Int16]
	@exclusivity(unchecked) var motionY: [Int16]
	@exclusivity(unchecked) var intra: [Bool]
	@exclusivity(unchecked) var pts: Int64 = 0
	/// Coded as an interlaced frame: samples above and below the picture repeat the edge line of the same field.
	@exclusivity(unchecked) var interlaced = false
	/// Of a field pair anchor: REFDIST and the motion data of the top and bottom field.
	@exclusivity(unchecked) var referenceDistance = 0
	@exclusivity(unchecked) var fields: [VC1FieldMotion?] = [nil, nil]
	/// Range mapping of the entry point (advanced profile), applied when the picture is shown.
	@exclusivity(unchecked) var rangeMapY: Int?
	@exclusivity(unchecked) var rangeMapUV: Int?

	var yStride: Int { mbWidth * 16 }
	var cStride: Int { mbWidth * 8 }

	init(mbWidth: Int, mbHeight: Int, width: Int, height: Int) {
		self.mbWidth = mbWidth
		self.mbHeight = mbHeight
		self.width = width
		self.height = height
		y = [UInt8](repeating: 0, count: mbWidth * mbHeight * 256)
		u = [UInt8](repeating: 128, count: mbWidth * mbHeight * 64)
		v = [UInt8](repeating: 128, count: mbWidth * mbHeight * 64)
		motionX = [Int16](repeating: 0, count: mbWidth * mbHeight * 4)
		motionY = [Int16](repeating: 0, count: mbWidth * mbHeight * 4)
		intra = [Bool](repeating: true, count: mbWidth * mbHeight * 4)
	}

	/// Runs `body` with the pointer to the samples of plane 0 (luma), 1 or 2.
	func withPlane(_ plane: Int, _ body: (UnsafeMutablePointer<UInt8>) -> Void) {
		func run(_ array: inout [UInt8]) { array.withUnsafeMutableBufferPointer { if let base = $0.baseAddress { body(base) } } }
		switch plane {
		case 0: run(&y)
		case 1: run(&u)
		default: run(&v)
		}
	}

	func copy() -> VC1Frame {
		let c = VC1Frame(mbWidth: mbWidth, mbHeight: mbHeight, width: width, height: height)
		c.y = y
		c.u = u
		c.v = v
		c.motionX = motionX
		c.motionY = motionY
		c.intra = intra
		c.interlaced = interlaced
		c.referenceDistance = referenceDistance
		c.fields = fields
		c.rangeMapY = rangeMapY
		c.rangeMapUV = rangeMapUV
		return c
	}

	/// The picture as it is shown: with the range mapping of the entry point applied, otherwise the picture itself.
	func shown() -> VC1Frame {
		guard rangeMapY != nil || rangeMapUV != nil else { return self }
		let c = copy()
		c.rangeMapY = nil
		c.rangeMapUV = nil
		func map(_ plane: inout [UInt8], _ r: Int?) {
			guard let r else { return }
			let table = (0..<256).map { UInt8(max(0, min(255, (((($0 - 128) * (r + 9)) + 4) >> 3) + 128))) }
			for i in 0..<plane.count { plane[i] = table[Int(plane[i])] }
		}
		map(&c.y, rangeMapY)
		map(&c.u, rangeMapUV)
		map(&c.v, rangeMapUV)
		return c
	}
}
