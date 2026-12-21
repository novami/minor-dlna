import Foundation

/// In-loop deblocking of interlaced frame pictures (10.10.4): every edge is filtered within one field, never across both.
nonisolated extension VC1Decoder {
	func deblockInterlaceFrame() {
		for plane in 0..<3 {
			// Horizontal edges of every macroblock first, then the vertical ones.
			deblockInterlaceRows(plane)
			deblockInterlaceColumns(plane)
		}
	}

	private func interlaceBlockType(_ plane: Int, _ mbX: Int, _ mbY: Int, _ block: Int) -> Int {
		if plane == 0 { return Int(blockType[(mbY * 2 + (block >> 1)) * lumaW + mbX * 2 + (block & 1)]) }
		return Int(blockType[chromaBase + (plane - 1) * chromaCount + mbY * mbW + mbX])
	}

	private func deblockInterlaceRows(_ plane: Int) {
		let intra = header.kind == .intra
		let pquant = header.pquant
		let stride = plane == 0 ? current.yStride : current.cStride
		let size = plane == 0 ? 16 : 8
		func splitsRows(_ t: Int) -> Bool { t == 1 || t == 3 }
		current.withPlane(plane) { pixels in
			// `after` is the first row below a block edge, the filter works on the rows of one field around it.
			func horizontal(_ x: Int, _ width: Int, mbY: Int, after: Int) {
				for segment in 0..<width / 4 {
					Self.filterSegment(pixels + (mbY * size + after) * stride + x + segment * 4, across: 2 * stride, along: 1, pquant: pquant)
				}
			}
			for mbY in 0..<mbH {
				let notLast = mbY < mbH - 1
				for mbX in 0..<mbW {
					let x = mbX * size
					if plane > 0 {
						if !intra && mbY > 0 && notLast && splitsRows(interlaceBlockType(plane, mbX, mbY, 0)) {
							horizontal(x, 8, mbY: mbY, after: 4)
							horizontal(x, 8, mbY: mbY, after: 5)
						}
						if notLast {
							horizontal(x, 8, mbY: mbY, after: 8)
							horizontal(x, 8, mbY: mbY, after: 9)
						}
						continue
					}
					let field = fieldTxMB[mbY * mbW + mbX]
					if intra {
						if !field {
							horizontal(x, 16, mbY: mbY, after: 8)
							horizontal(x, 16, mbY: mbY, after: 9)
						}
						if notLast {
							horizontal(x, 16, mbY: mbY, after: 16)
							horizontal(x, 16, mbY: mbY, after: 17)
						}
						continue
					}
					for block in 0..<4 {
						let bx = x + (block & 1) * 8
						let lower = block >= 2
						let split = splitsRows(interlaceBlockType(plane, mbX, mbY, block))
						if !field {
							if lower ? (notLast && split) : (mbY > 0 && split) {
								horizontal(bx, 8, mbY: mbY, after: lower ? 12 : 4)
								horizontal(bx, 8, mbY: mbY, after: lower ? 13 : 5)
							}
							if !lower || notLast {
								horizontal(bx, 8, mbY: mbY, after: lower ? 16 : 8)
								horizontal(bx, 8, mbY: mbY, after: lower ? 17 : 9)
							}
						} else {
							// Blocks 0 and 1 hold the top field, blocks 2 and 3 the bottom field.
							let shift = lower ? 1 : 0
							if split { horizontal(bx, 8, mbY: mbY, after: 8 + shift) }
							if notLast { horizontal(bx, 8, mbY: mbY, after: 16 + shift) }
						}
					}
				}
			}
		}
	}

	private func deblockInterlaceColumns(_ plane: Int) {
		let intra = header.kind == .intra
		let pquant = header.pquant
		let stride = plane == 0 ? current.yStride : current.cStride
		let size = plane == 0 ? 16 : 8
		func splitsColumns(_ t: Int) -> Bool { t == 2 || t == 3 }
		current.withPlane(plane) { pixels in
			// `after` is the first column right of a block edge, `lines` rows of one field are filtered from `firstRow`.
			func vertical(_ mbX: Int, _ mbY: Int, after: Int, firstRow: Int, lines: Int) {
				for segment in 0..<lines / 4 {
					Self.filterSegment(pixels + (mbY * size + firstRow + segment * 8) * stride + mbX * size + after, across: 1, along: 2 * stride,
						pquant: pquant)
				}
			}
			for mbY in 0..<mbH {
				for mbX in 0..<mbW {
					let notLast = mbX < mbW - 1
					if plane > 0 {
						if !intra && splitsColumns(interlaceBlockType(plane, mbX, mbY, 0)) {
							vertical(mbX, mbY, after: 4, firstRow: 0, lines: 4)
							vertical(mbX, mbY, after: 4, firstRow: 1, lines: 4)
						}
						if notLast {
							vertical(mbX, mbY, after: 8, firstRow: 0, lines: 4)
							vertical(mbX, mbY, after: 8, firstRow: 1, lines: 4)
						}
						continue
					}
					let field = fieldTxMB[mbY * mbW + mbX]
					if intra {
						for parity in 0..<2 {
							vertical(mbX, mbY, after: 8, firstRow: parity, lines: 8)
							if notLast { vertical(mbX, mbY, after: 16, firstRow: parity, lines: 8) }
						}
						continue
					}
					for block in 0..<4 {
						let left = block & 1 == 0
						let lower = block >= 2
						let split = splitsColumns(interlaceBlockType(plane, mbX, mbY, block))
						let edges = left ? (split ? 4 : 0, 8) : (split ? 12 : 0, notLast ? 16 : 0)
						for n in 0..<2 {
							let edge = n == 0 ? edges.0 : edges.1
							if edge == 0 { continue }
							if field {
								vertical(mbX, mbY, after: edge, firstRow: lower ? 1 : 0, lines: 8)
							} else {
								vertical(mbX, mbY, after: edge, firstRow: lower ? 8 : 0, lines: 4)
								vertical(mbX, mbY, after: edge, firstRow: lower ? 9 : 1, lines: 4)
							}
						}
					}
				}
			}
		}
	}
}
