import Foundation

/// The motion vector predictor scaling of interlaced field pictures (10.3.5.4.3 and 10.4.6).
nonisolated struct VC1FieldScale {
	/// The zoned formula gives the predictor of the same polarity field, otherwise that of the opposite one.
	var zonedIsSame: Bool
	/// The factor of the other predictor.
	var simple: Int
	var scale1: Int
	var scale2: Int
	var zoneX: Int
	var zoneY: Int
	var offsetX: Int
	var offsetY: Int

	private static func make(_ zonedIsSame: Bool, _ v: [Int]) -> VC1FieldScale {
		VC1FieldScale(zonedIsSame: zonedIsSame, simple: v[0], scale1: v[1], scale2: v[2], zoneX: v[3], zoneY: v[4], offsetX: v[5], offsetY: v[6])
	}

	// Table 113: current field first. Table 114: current field second. Table 115: backward prediction of a first B field.
	private static let first = [[128, 512, 219, 32, 8, 37, 10], [192, 341, 236, 48, 12, 20, 5], [213, 307, 242, 53, 13, 14, 4], [224, 293, 245, 56, 14, 11, 3]]
	private static let second = [[128, 512, 219, 32, 8, 37, 10], [64, 1024, 204, 16, 4, 52, 13], [43, 1536, 200, 11, 3, 56, 14], [32, 2048, 198, 8, 2, 58, 15]]
	private static let backward = [[171, 384, 230, 43, 11, 26, 7], [205, 320, 239, 51, 13, 17, 4], [219, 299, 244, 55, 14, 12, 3], [228, 288, 246, 57, 14, 10, 3]]

	static func forward(secondField: Bool, distance: Int) -> VC1FieldScale { make(true, (secondField ? second : first)[min(distance, 3)]) }
	static func backwardFirst(distance: Int) -> VC1FieldScale { make(false, backward[min(distance, 3)]) }
}

/// The predictors of one macroblock or block for the two reference fields.
nonisolated struct VC1FieldPredictors {
	typealias Pair = (same: (Int, Int), opposite: (Int, Int))
	var value: Pair = ((0, 0), (0, 0))
	var above: Pair?
	var left: Pair?
	var dominantOpposite = true
}

nonisolated extension VC1Decoder {
	/// The candidate from the block at (bx, by): nil outside the picture, `intra` when it has no vector.
	private func fieldCandidate(_ context: VC1FieldMotion, _ bx: Int, _ by: Int) -> (x: Int, y: Int, opposite: Bool, intra: Bool)? {
		guard bx >= 0, by >= 0, bx < lumaW, by < mbH * 2 else { return nil }
		let i = by * lumaW + bx
		return (Int(context.x[i]), Int(context.y[i]), context.opposite[i], context.intra[i])
	}

	/// Candidates A (above), B and C (left) of the block at (bx, by), as in Figures 115 and 116.
	private func fieldNeighbours(_ context: VC1FieldMotion, bx: Int, by: Int, whole: Bool) -> [(x: Int, y: Int, opposite: Bool, intra: Bool)?] {
		let lastColumn = (bx / 2) == mbW - 1
		let b: (Int, Int)
		if whole {
			b = lastColumn ? (header.motion == .mixed ? bx - 2 : bx - 1, by - 1) : (bx + 2, by - 1)
		} else if bx & 1 == 1 && by & 1 == 0 {
			b = lastColumn ? (bx - 1, by - 1) : (bx + 1, by - 1)
		} else if (bx == 0 && by & 1 == 0) || (bx & 1 == 0 && by & 1 == 1) {
			b = (bx + 1, by - 1)
		} else {
			b = (bx - 1, by - 1)
		}
		return [fieldCandidate(context, bx, by - 1), fieldCandidate(context, b.0, b.1), fieldCandidate(context, bx - 1, by)]
	}

	/// A vector component moved from one reference field to the other (Figures 119 and 127).
	private func scaledComponent(_ value: Int, vertical: Bool, toSame: Bool, _ scale: VC1FieldScale) -> Int {
		let halfPel = header.motion == .halfPel || header.motion == .halfPelBilinear ? 1 : 0
		let n = value >> halfPel
		guard toSame == scale.zonedIsSame else { return ((n * scale.simple) >> 8) << halfPel }
		let zone = vertical ? scale.zoneY : scale.zoneX
		var scaled = n
		if abs(n) <= (vertical ? 63 : 255) {
			if abs(n) < zone {
				scaled = (n * scale.scale1) >> 8
			} else {
				let offset = vertical ? scale.offsetY : scale.offsetX
				scaled = ((n * scale.scale2) >> 8) + (n < 0 ? -offset : offset)
			}
		}
		if vertical {
			let range = [128, 256, 512, 1024][header.mvRange] / 2
			scaled = header.parity == 1 && !toSame ? max(-range + 1, min(range, scaled)) : max(-range, min(range - 1, scaled))
		} else {
			let range = [256, 512, 2048, 4096][header.mvRange]
			scaled = max(-range, min(range - 1, scaled))
		}
		return scaled << halfPel
	}

	/// The predictors of the block at (bx, by). `scale` is nil when the picture has one reference field.
	func fieldPredictors(_ context: VC1FieldMotion, bx: Int, by: Int, whole: Bool, scale: VC1FieldScale?) -> VC1FieldPredictors {
		let neighbours = fieldNeighbours(context, bx: bx, by: by, whole: whole)
		let pairs: [VC1FieldPredictors.Pair?] = neighbours.map { candidate in
			guard let c = candidate, !c.intra else { return nil }
			let v = (c.x, c.y)
			guard let scale else { return (v, v) }
			if c.opposite { return ((scaledComponent(c.x, vertical: false, toSame: true, scale), scaledComponent(c.y, vertical: true, toSame: true, scale)), v) }
			return (v, (scaledComponent(c.x, vertical: false, toSame: false, scale), scaledComponent(c.y, vertical: true, toSame: false, scale)))
		}
		var result = VC1FieldPredictors()
		result.above = pairs[0]
		result.left = pairs[2]
		// Without the block above, only the one to the left counts.
		let used = neighbours[0] == nil ? [2] : [0, 1, 2]
		let inter = used.compactMap { pairs[$0] }
		let oppositeCount = used.filter { pairs[$0] != nil && neighbours[$0]?.opposite == true }.count
		result.dominantOpposite = oppositeCount >= inter.count - oppositeCount
		if inter.count == 1 {
			result.value = inter[0]
		} else if inter.count > 1 {
			func median(_ values: [Int]) -> Int { max(min(values[0], values[1]), min(max(values[0], values[1]), values[2])) }
			let zero: VC1FieldPredictors.Pair = ((0, 0), (0, 0))
			let all = (0..<3).map { pairs[$0] ?? zero }
			result.value = ((median(all.map(\.same.0)), median(all.map(\.same.1))), (median(all.map(\.opposite.0)), median(all.map(\.opposite.1))))
		}
		return result
	}
}
