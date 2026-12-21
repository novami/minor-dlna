import Foundation

nonisolated extension VC1Decoder {
	/// Overlap smoothing, writing the intra blocks, and the in-loop deblocking filter.
	func finishPicture(_ seq: VC1Sequence) {
		if overlapActive {
			smoothOverlap(seq)
			commitIntraBlocks()
		}
		if seq.loopFilter {
			if header.frameInterlace { deblockInterlaceFrame() } else { deblock(seq) }
		}
	}

	// MARK: Overlap smoothing (8.5)

	private func smoothOverlap(_ seq: VC1Sequence) {
		let intraPicture = header.kind == .intra || header.kind == .biIntra
		let selective = seq.profile == .advanced && intraPicture && header.pquant <= 8 && header.overlapMode == 2
		for plane in 0..<3 {
			let columns = plane == 0 ? lumaW : mbW
			let rows = plane == 0 ? mbH * 2 : mbH
			let stride = plane == 0 ? current.yStride : current.cStride
			let base = plane == 0 ? 0 : chromaBase + (plane - 1) * chromaCount
			let blockPerMB = plane == 0 ? 2 : 1
			func edgeAllowed(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Bool {
				guard intraBlockMap[base + y0 * columns + x0], intraBlockMap[base + y1 * columns + x1] else { return false }
				guard selective else { return true }
				let m0 = (y0 / blockPerMB) * mbW + x0 / blockPerMB
				let m1 = (y1 / blockPerMB) * mbW + x1 / blockPerMB
				return m0 == m1 ? overlapFlags[m0] : (overlapFlags[m0] && overlapFlags[m1])
			}
			overlapPlane[plane].withUnsafeMutableBufferPointer { pixels in
				for by in 0..<rows {
					for bx in 1..<max(columns, 1) where edgeAllowed(bx - 1, by, bx, by) {
						for i in 0..<8 {
							let o = (by * 8 + i) * stride + bx * 8
							Self.smooth(pixels, o - 2, o - 1, o, o + 1, even: i & 1 == 0)
						}
					}
				}
				for by in 1..<max(rows, 1) where !header.frameInterlace {
					for bx in 0..<columns where edgeAllowed(bx, by - 1, bx, by) {
						for i in 0..<8 {
							let o = by * 8 * stride + bx * 8 + i
							Self.smooth(pixels, o - 2 * stride, o - stride, o, o + stride, even: i & 1 == 0)
						}
					}
				}
			}
		}
	}

	private static func smooth(_ p: UnsafeMutableBufferPointer<Int16>, _ i0: Int, _ i1: Int, _ i2: Int, _ i3: Int, even: Bool) {
		let x0 = Int(p[i0]), x1 = Int(p[i1]), x2 = Int(p[i2]), x3 = Int(p[i3])
		let r0 = even ? 4 : 3
		let r1 = even ? 3 : 4
		p[i0] = Int16(truncatingIfNeeded: (7 * x0 + x3 + r0) >> 3)
		p[i1] = Int16(truncatingIfNeeded: (-x0 + 7 * x1 + x2 + x3 + r1) >> 3)
		p[i2] = Int16(truncatingIfNeeded: (x0 + x1 + 7 * x2 - x3 + r0) >> 3)
		p[i3] = Int16(truncatingIfNeeded: (x0 + 7 * x3 + r1) >> 3)
	}

	private func commitIntraBlocks() {
		for plane in 0..<3 {
			let columns = plane == 0 ? lumaW : mbW
			let rows = plane == 0 ? mbH * 2 : mbH
			let stride = plane == 0 ? current.yStride : current.cStride
			let base = plane == 0 ? 0 : chromaBase + (plane - 1) * chromaCount
			for by in 0..<rows {
				for bx in 0..<columns where intraBlockMap[base + by * columns + bx] {
					for r in 0..<8 {
						let o = (by * 8 + r) * stride + bx * 8
						let d = destinationRow(VC1BlockPosition(plane: plane, x: bx, y: by), r) * stride + bx * 8
						for c in 0..<8 {
							let v = max(0, min(255, Int(overlapPlane[plane][o + c]) + 128))
							switch plane {
							case 0: current.y[d + c] = UInt8(v)
							case 1: current.u[d + c] = UInt8(v)
							default: current.v[d + c] = UInt8(v)
							}
						}
					}
				}
			}
		}
	}

	// MARK: Deblocking (8.6)

	/// Filters one line of eight samples across an edge, `step` apart; returns false when the other lines of the segment stay untouched.
	private static func filterCenter(_ p: UnsafeMutablePointer<UInt8>, _ step: Int, _ pquant: Int) -> Bool {
		let p1 = Int(p[-4 * step]), p2 = Int(p[-3 * step]), p3 = Int(p[-2 * step]), p4 = Int(p[-step])
		let p5 = Int(p[0]), p6 = Int(p[step]), p7 = Int(p[2 * step]), p8 = Int(p[3 * step])
		let a0 = (2 * (p3 - p6) - 5 * (p4 - p5) + 4) >> 3
		guard abs(a0) < pquant else { return false }
		let a1 = (2 * (p1 - p4) - 5 * (p2 - p3) + 4) >> 3
		let a2 = (2 * (p5 - p8) - 5 * (p6 - p7) + 4) >> 3
		let a3 = min(abs(a1), abs(a2))
		guard a3 < abs(a0) else { return false }
		var d = 5 * ((a0 < 0 ? -a3 : a3) - a0) / 8
		let clip = (p4 - p5) / 2
		if clip == 0 { return false }
		if clip > 0 { d = max(0, min(clip, d)) } else { d = min(0, max(clip, d)) }
		p[-step] = UInt8(truncatingIfNeeded: p4 - d)
		p[0] = UInt8(truncatingIfNeeded: p5 + d)
		return true
	}

	private static func filterOther(_ p: UnsafeMutablePointer<UInt8>, _ step: Int, _ pquant: Int) {
		let p1 = Int(p[-4 * step]), p2 = Int(p[-3 * step]), p3 = Int(p[-2 * step]), p4 = Int(p[-step])
		let p5 = Int(p[0]), p6 = Int(p[step]), p7 = Int(p[2 * step]), p8 = Int(p[3 * step])
		let a0 = (2 * (p3 - p6) - 5 * (p4 - p5) + 4) >> 3
		guard abs(a0) < pquant else { return }
		let a1 = (2 * (p1 - p4) - 5 * (p2 - p3) + 4) >> 3
		let a2 = (2 * (p5 - p8) - 5 * (p6 - p7) + 4) >> 3
		let a3 = min(abs(a1), abs(a2))
		guard a3 < abs(a0) else { return }
		var d = 5 * ((a0 < 0 ? -a3 : a3) - a0) / 8
		let clip = (p4 - p5) / 2
		if clip > 0 {
			d = max(0, min(clip, d))
		} else if clip < 0 {
			d = min(0, max(clip, d))
		} else {
			return
		}
		p[-step] = UInt8(truncatingIfNeeded: p4 - d)
		p[0] = UInt8(truncatingIfNeeded: p5 + d)
	}

	/// Filters four lines across an edge: `across` is the step through the edge, `along` the step to the next line.
	static func filterSegment(_ origin: UnsafeMutablePointer<UInt8>, across: Int, along: Int, pquant: Int) {
		guard filterCenter(origin + 2 * along, across, pquant) else { return }
		filterOther(origin, across, pquant)
		filterOther(origin + along, across, pquant)
		filterOther(origin + 3 * along, across, pquant)
	}

	func deblock(_ seq: VC1Sequence) {
		let allBlocks = header.kind != .predicted
		for plane in 0..<3 {
			let columns = plane == 0 ? lumaW : mbW
			let rows = plane == 0 ? mbH * 2 : mbH
			let stride = plane == 0 ? current.yStride : current.cStride
			let base = plane == 0 ? 0 : chromaBase + (plane - 1) * chromaCount
			let pquant = header.pquant
			func run(_ pixels: UnsafeMutablePointer<UInt8>) {
				// Edge pass: 0 horizontal block edges, 1 horizontal inner edges, 2 vertical block edges, 3 vertical inner edges.
				for pass in 0..<4 {
					let horizontal = pass < 2
					let inner = pass & 1 == 1
					for by in 0..<rows {
						for bx in 0..<columns {
							if !inner && (horizontal ? by == 0 : bx == 0) { continue }
							let idx = base + by * columns + bx
							for half in 0..<2 {
								// B fields also filter the edges between coded subblocks (10.10.3).
								let codedEdges = header.fieldPair && header.kind == .bidirectional
								let filter = allBlocks && !(inner && codedEdges) ? !inner : edgeNeedsFilter(plane: plane, idx: idx, columns: columns,
									horizontal: horizontal, inner: inner, half: half)
								guard filter else { continue }
								let x = bx * 8 + (horizontal ? half * 4 : (inner ? 4 : 0))
								let y = by * 8 + (horizontal ? (inner ? 4 : 0) : half * 4)
								Self.filterSegment(pixels + y * stride + x, across: horizontal ? stride : 1, along: horizontal ? 1 : stride,
									pquant: pquant)
							}
						}
					}
				}
			}
			current.withPlane(plane, run)
		}
	}

	/// The rules of 8.6.2 for one four sample segment of an edge of a P picture.
	private func edgeNeedsFilter(plane: Int, idx: Int, columns: Int, horizontal: Bool, inner: Bool, half: Int) -> Bool {
		let quad = Int(blockQuad[idx])
		let type = Int(blockType[idx])
		if inner {
			// Edges inside a block exist for the transform types that split it in that direction.
			if horizontal {
				guard type == 1 || type == 3 else { return false }
				return (quad >> half) & 1 == 1 || (quad >> (2 + half)) & 1 == 1
			}
			guard type == 2 || type == 3 else { return false }
			return (quad >> (2 * half)) & 1 == 1 || (quad >> (2 * half + 1)) & 1 == 1
		}
		let other = horizontal ? idx - columns : idx - 1
		if blockIntra[idx] || blockIntra[other] { return true }
		if blockVector(plane, idx, columns) != blockVector(plane, other, columns) { return true }
		let q = Int(blockQuad[other])
		if horizontal { return (q >> (2 + half)) & 1 == 1 || (quad >> half) & 1 == 1 }
		return (q >> (1 + 2 * half)) & 1 == 1 || (quad >> (2 * half)) & 1 == 1
	}

	private func blockVector(_ plane: Int, _ idx: Int, _ columns: Int) -> Int {
		// In field pictures vectors that point to different fields differ.
		if plane == 0 {
			let other = header.fieldPair && contextFields.0.opposite[idx] ? 1 << 40 : 0
			return Int(current.motionX[idx]) << 16 | (Int(current.motionY[idx]) & 0xFFFF) | other
		}
		let mb = (idx - chromaBase) % chromaCount
		let other = header.fieldPair && chromaOpposite[mb] ? 1 << 40 : 0
		return Int(chromaMotionX[mb]) << 16 | (Int(chromaMotionY[mb]) & 0xFFFF) | other
	}
}
