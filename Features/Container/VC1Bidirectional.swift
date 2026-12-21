import Foundation

nonisolated extension VC1Decoder {
	private static let inverse = [256, 128, 85, 64, 51, 43, 37, 32]

	func decodeBidirectionalPicture(_ seq: VC1Sequence) throws {
		guard previousAnchor != nil, reference != nil else { throw VC1Error.corrupt }
		let count = mbW * mbH
		forwardX = [Int16](repeating: 0, count: count)
		forwardY = forwardX
		backwardX = forwardX
		backwardY = forwardX
		scaleFactor = bidirectionalScale()
		for mbY in 0..<mbH {
			for mbX in 0..<mbW {
				try decodeBidirectionalMacroblock(mbX: mbX, mbY: mbY)
				if bits.overrun { throw VC1Error.corrupt }
			}
		}
	}

	/// ScaleFactor of direct mode from BFRACTION (8.4.5.4).
	func bidirectionalScale() -> Int { header.fractionNumerator * Self.inverse[header.fractionDenominator - 1] }

	private enum Prediction { case forward, backward, interpolated }

	// MARK: Direct mode

	/// The vector of the co-located macroblock of the later anchor, in quarter samples (section 8.4.5.4).
	private func colocatedVector(mbX: Int, mbY: Int) -> (Int, Int) {
		guard let later = reference else { return (0, 0) }
		let base = mbY * 2 * lumaW + mbX * 2
		let blocks = [base, base + 1, base + lumaW, base + lumaW + 1].filter { !later.intra[$0] }
		var vx = 0, vy = 0
		func median3(_ a: Int, _ b: Int, _ c: Int) -> Int { max(min(a, b), min(max(a, b), c)) }
		let xs = blocks.map { Int(later.motionX[$0]) }, ys = blocks.map { Int(later.motionY[$0]) }
		switch blocks.count {
		case 4:
			let sx = xs.sorted(), sy = ys.sorted()
			vx = (sx[1] + sx[2]) / 2
			vy = (sy[1] + sy[2]) / 2
		case 3:
			vx = median3(xs[0], xs[1], xs[2])
			vy = median3(ys[0], ys[1], ys[2])
		case 2:
			vx = (xs[0] + xs[1]) / 2
			vy = (ys[0] + ys[1]) / 2
		default:
			return (0, 0)
		}
		return (vx, vy)
	}

	/// The forward and backward vectors of direct mode (Figure 69).
	private func directVectors(mbX: Int, mbY: Int) -> ((Int, Int), (Int, Int)) {
		let (vx, vy) = colocatedVector(mbX: mbX, mbY: mbY)
		let half = header.motion == .halfPelBilinear
		func scale(_ v: Int, _ factor: Int) -> Int { half ? 2 * ((v * factor + 255) >> 9) : (v * factor + 128) >> 8 }
		var forward = (scale(vx, scaleFactor), scale(vy, scaleFactor))
		var backward = (scale(vx, scaleFactor - 256), scale(vy, scaleFactor - 256))
		let qx = mbX * 64, qy = mbY * 64
		let maxX = mbW * 64 - 4, maxY = mbH * 64 - 4
		func limit(_ v: inout (Int, Int)) {
			if qx + v.0 < -60 { v.0 = -60 - qx } else if qx + v.0 > maxX { v.0 = maxX - qx }
			if qy + v.1 < -60 { v.1 = -60 - qy } else if qy + v.1 > maxY { v.1 = maxY - qy }
		}
		limit(&forward)
		limit(&backward)
		return (forward, backward)
	}

	// MARK: Vector prediction

	private func predictFrom(_ xs: [Int16], _ ys: [Int16], mbX: Int, mbY: Int) -> (Int, Int) {
		func candidate(_ x: Int, _ y: Int) -> (Int, Int, Bool) {
			guard x >= 0, y >= 0, x < mbW, y < mbH else { return (0, 0, false) }
			return (Int(xs[y * mbW + x]), Int(ys[y * mbW + x]), true)
		}
		let a = candidate(mbX, mbY - 1)
		let c = candidate(mbX - 1, mbY)
		let b = mbX == mbW - 1 ? candidate(mbX - 1, mbY - 1) : candidate(mbX + 1, mbY - 1)
		func median(_ p: Int, _ q: Int, _ r: Int) -> Int { max(min(p, q), min(max(p, q), r)) }
		var px = 0, py = 0
		if a.2 {
			if !c.2 && !b.2 {
				px = a.0
				py = a.1
			} else {
				px = median(a.0, b.0, c.0)
				py = median(a.1, b.1, c.1)
			}
		} else if c.2 {
			px = c.0
			py = c.1
		}
		// The main profile measures the pull back in half the units of the advanced profile.
		let scale = advanced ? 1 : 2
		let qx = mbX * 64 / scale, qy = mbY * 64 / scale
		let limit = advanced ? -60 : -28
		let maxX = advanced ? mbW * 64 - 4 : mbW * 32 - 4
		let maxY = advanced ? mbH * 64 - 4 : mbH * 32 - 4
		if qx + px < limit { px = limit - qx }
		if qx + px > maxX { px = maxX - qx }
		if qy + py < limit { py = limit - qy }
		if qy + py > maxY { py = maxY - qy }
		return (px, py)
	}

	// MARK: Macroblocks

	private func decodeBidirectionalMacroblock(mbX: Int, mbY: Int) throws {
		let index = mbY * mbW + mbX
		let direct = header.direct?[index] ?? bits.flag()
		let skipped = header.skip?[index] ?? bits.flag()
		let lumaIndex = mbY * 2 * lumaW + mbX * 2
		for i in 0..<4 { storeIntraBlockMark(bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1)) }
		for i in 0..<4 { current.intra[lumaIndex + (i & 1) + (i >> 1) * lumaW] = false; blockIntra[lumaIndex + (i & 1) + (i >> 1) * lumaW] = false }
		if direct {
			let (f, b) = directVectors(mbX: mbX, mbY: mbY)
			storeVectors(index, forward: f, backward: b)
			predictBidirectional(mbX: mbX, mbY: mbY, forward: f, backward: b)
			if skipped { return }
			try residual(mbX: mbX, mbY: mbY, more: true)
			return
		}
		var first = VC1MotionData()
		if !skipped { first = try readMotionData() }
		if first.intra {
			storeVectors(index, forward: (0, 0), backward: (0, 0))
			try decodeIntraBidirectional(mbX: mbX, mbY: mbY, more: first.more)
			return
		}
		let fractionHigh = header.fractionNumerator * 2 >= header.fractionDenominator
		var type = Prediction.interpolated
		if bits.flag() {
			if !bits.flag() { type = fractionHigh ? .forward : .backward } else { type = .interpolated }
		} else {
			type = fractionHigh ? .backward : .forward
		}
		var second = VC1MotionData()
		if type == .interpolated && !skipped && first.more { second = try readMotionData() }
		let (directForward, directBackward) = directVectors(mbX: mbX, mbY: mbY)
		var forward = directForward
		var backward = directBackward
		let predictedForward = predictFrom(forwardX, forwardY, mbX: mbX, mbY: mbY)
		let predictedBackward = predictFrom(backwardX, backwardY, mbX: mbX, mbY: mbY)
		switch type {
		case .forward: forward = skipped ? predictedForward : wrapVector(predictedForward, first)
		case .backward: backward = skipped ? predictedBackward : wrapVector(predictedBackward, first)
		case .interpolated:
			backward = skipped ? predictedBackward : wrapVector(predictedBackward, first)
			forward = skipped ? predictedForward : wrapVector(predictedForward, second)
		}
		storeVectors(index, forward: forward, backward: backward)
		predictBidirectional(mbX: mbX, mbY: mbY, forward: type == .backward ? nil : forward, backward: type == .forward ? nil : backward)
		if skipped { return }
		let more = type == .interpolated ? (first.more && second.more) : first.more
		if more { try residual(mbX: mbX, mbY: mbY, more: true) }
	}

	private func storeVectors(_ index: Int, forward: (Int, Int), backward: (Int, Int)) {
		forwardX[index] = Int16(truncatingIfNeeded: forward.0)
		forwardY[index] = Int16(truncatingIfNeeded: forward.1)
		backwardX[index] = Int16(truncatingIfNeeded: backward.0)
		backwardY[index] = Int16(truncatingIfNeeded: backward.1)
	}

	/// CBPCY, MQDIFF and the blocks of an inter macroblock.
	private func residual(mbX: Int, mbY: Int, more: Bool) throws {
		guard let cbp = Self.cbpInter[header.cbpTable].read(&bits) else { throw VC1Error.corrupt }
		let mquant = macroblockQuantizer(x: mbX, y: mbY)
		try decodeInterBlocks(mbX: mbX, mbY: mbY, mquant: mquant, coded: (0..<6).map { (cbp >> (5 - $0)) & 1 == 1 })
	}

	private func decodeIntraBidirectional(mbX: Int, mbY: Int, more: Bool) throws {
		for i in 0..<4 { storeIntraBlockMark(bx: mbX * 2 + (i & 1), by: mbY * 2 + (i >> 1)) }
		blockIntra[chromaBase + mbY * mbW + mbX] = true
		blockIntra[chromaBase + chromaCount + mbY * mbW + mbX] = true
		var acPred = false
		var cbp = 0
		var mquant = 0
		if more {
			acPred = bits.flag()
			guard let c = Self.cbpInter[header.cbpTable].read(&bits) else { throw VC1Error.corrupt }
			cbp = c
			mquant = macroblockQuantizer(x: mbX, y: mbY)
		} else {
			mquant = macroblockQuantizer(x: mbX, y: mbY)
			acPred = bits.flag()
		}
		try decodeIntraMacroblock(mbX: mbX, mbY: mbY, mquant: mquant, cbp: cbp, acPred: acPred, inPicture: true)
	}

	// MARK: Motion compensation

	/// Predicts the macroblock from the earlier anchor (forward), the later anchor (backward) or the average of both.
	private func predictBidirectional(mbX: Int, mbY: Int, forward: (Int, Int)?, backward: (Int, Int)?) {
		guard let past = previousAnchor, let future = reference else { return }
		var first = true
		for (vector, frame) in [(forward, past), (backward, future)] {
			guard let v = vector else { continue }
			let (mx, my) = advanced ? v : (pullBack(v.0, position: mbX * 16, extent: mbW * 16, margin: 16),
				pullBack(v.1, position: mbY * 16, extent: mbH * 16, margin: 16))
			var cx = (mx + [0, 0, 0, 1][mx & 3]) >> 1
			var cy = (my + [0, 0, 0, 1][my & 3]) >> 1
			if sequence?.fastUVMC == true {
				cx -= cx % 2
				cy -= cy % 2
			}
			for plane in 0..<3 {
				let size = plane == 0 ? 16 : 8
				let region = VC1Region(x: mbX * size, y: mbY * size, width: size, height: size, mvX: plane == 0 ? mx : cx, mvY: plane == 0 ? my : cy)
				blend(plane, from: frame, region: region, average: !first)
			}
			first = false
		}
	}

	/// Writes the prediction, or averages it with what is there (the second prediction of an interpolated macroblock).
	private func blend(_ plane: Int, from frame: VC1Frame, region: VC1Region, average: Bool) {
		let stride = plane == 0 ? current.yStride : current.cStride
		let size = region.width
		var scratch = [UInt8](repeating: 0, count: size * size)
		current.withPlane(plane) { d in
			if !average {
				interpolate(plane, region, from: frame, into: d + region.y * stride + region.x, stride: stride)
				return
			}
			scratch.withUnsafeMutableBufferPointer { s in
				if let base = s.baseAddress { interpolate(plane, region, from: frame, into: base, stride: size) }
			}
			for r in 0..<size {
				for c in 0..<size {
					let o = (region.y + r) * stride + region.x + c
					d[o] = UInt8((Int(d[o]) + Int(scratch[r * size + c]) + 1) >> 1)
				}
			}
		}
	}
}
