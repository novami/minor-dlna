import Accelerate
import Foundation

/// Decodes Vorbis I audio as the specification describes it (floor type 1 only, which every encoder in use writes).
nonisolated final class VorbisDecoder: AudioDecoder {
	enum Failure: Error { case invalid(String) }

	let channels: Int
	let sampleRate: Double

	// MARK: Setup

	private struct Floor {
		var classOfPartition: [Int] = []
		var classDimensions: [Int] = []
		var classSubclasses: [Int] = []
		var classMasterbook: [Int] = []
		var subclassBooks: [[Int]] = []
		var multiplier = 1
		var xList: [Int] = []
		var sortOrder: [Int] = []
	}

	private struct Residue {
		var type = 0
		var begin = 0, end = 0, partitionSize = 1
		var classifications = 1
		var classbook = 0
		var books: [[Int]] = []
	}

	private struct Mapping {
		var submaps = 1
		var coupling: [(magnitude: Int, angle: Int)] = []
		var mux: [Int] = []
		var floors: [Int] = []
		var residues: [Int] = []
	}

	private var books: [VorbisCodebook] = []
	private var floors: [Floor] = []
	private var residues: [Residue] = []
	private var mappings: [Mapping] = []
	private var modes: [(long: Bool, mapping: Int)] = []
	private var blocksizes = [0, 0]
	private var windows: [Int: [Float]] = [:]

	// MARK: Decoder state

	private var previous: [[Float]] = [] // windowed output of the previous block per channel
	private var previousSize = 0
	private var dct: [Int: vDSP.DCT] = [:]
	private let order: [Int] // output channel -> stream channel

	/// From the codec data of Matroska: the three headers in Xiph lacing.
	convenience init(codecPrivate p: [UInt8]) throws {
		var c = Cursor(p)
		guard try c.u8() == 2 else { throw Failure.invalid("codec data") }
		var sizes: [Int] = []
		for _ in 0..<2 {
			var n = 0
			while true {
				let x = try c.u8()
				n += x
				if x != 255 { break }
			}
			sizes.append(n)
		}
		try self.init(headers: [try c.take(sizes[0]), try c.take(sizes[1]), try c.take(c.remaining)])
	}

	/// `headers` are the three Vorbis header packets: identification, comment and setup.
	init(headers: [[UInt8]]) throws {
		guard headers.count == 3, headers[0].count >= 30, headers[0][0] == 1, headers[2].first == 5 else { throw Failure.invalid("headers") }
		var id = VorbisBits(Array(headers[0].dropFirst(7)))
		guard id.read(32) == 0 else { throw Failure.invalid("version") }
		channels = id.read(8)
		sampleRate = Double(id.read(32))
		_ = id.read(32)
		_ = id.read(32)
		_ = id.read(32)
		blocksizes = [1 << id.read(4), 1 << id.read(4)]
		guard channels > 0, sampleRate > 0, blocksizes[0] >= 64, blocksizes[1] <= 8192, blocksizes[0] <= blocksizes[1] else { throw Failure.invalid("identification") }
		// The channel order of the stream to the order the rest of the app uses (L R C LFE Ls Rs ...).
		let orders: [Int: [Int]] = [3: [0, 2, 1], 5: [0, 2, 1, 3, 4], 6: [0, 2, 1, 5, 3, 4], 7: [0, 2, 1, 6, 3, 4, 5], 8: [0, 2, 1, 7, 3, 4, 5, 6]]
		order = orders[channels] ?? Array(0..<channels)
		try readSetup(Array(headers[2].dropFirst(7)))
		previous = Array(repeating: [], count: channels)
	}

	private func readSetup(_ data: [UInt8]) throws {
		var b = VorbisBits(data)
		for _ in 0..<b.read(8) + 1 { books.append(try VorbisCodebook(&b)) }
		for _ in 0..<b.read(6) + 1 where b.read(16) != 0 { throw Failure.invalid("time domain transform") }
		for _ in 0..<b.read(6) + 1 {
			guard b.read(16) == 1 else { throw Failure.invalid("floor type 0 is not supported") }
			floors.append(try readFloor(&b))
		}
		for _ in 0..<b.read(6) + 1 {
			var r = Residue()
			r.type = b.read(16)
			guard r.type <= 2 else { throw Failure.invalid("residue type") }
			r.begin = b.read(24)
			r.end = b.read(24)
			r.partitionSize = b.read(24) + 1
			r.classifications = b.read(6) + 1
			r.classbook = b.read(8)
			guard r.classbook < books.count else { throw Failure.invalid("classbook") }
			var cascade: [Int] = []
			for _ in 0..<r.classifications {
				let low = b.read(3)
				cascade.append((b.flag() ? b.read(5) : 0) * 8 + low)
			}
			for c in cascade {
				var row = [Int](repeating: -1, count: 8)
				for j in 0..<8 where c >> j & 1 == 1 {
					row[j] = b.read(8)
					guard row[j] < books.count, !books[row[j]].vectors.isEmpty else { throw Failure.invalid("residue book") }
				}
				r.books.append(row)
			}
			residues.append(r)
		}
		for _ in 0..<b.read(6) + 1 {
			guard b.read(16) == 0 else { throw Failure.invalid("mapping type") }
			var m = Mapping()
			if b.flag() { m.submaps = b.read(4) + 1 }
			if b.flag() {
				let bits = VorbisBits.ilog(channels - 1)
				for _ in 0..<b.read(8) + 1 {
					let magnitude = b.read(bits), angle = b.read(bits)
					guard magnitude != angle, magnitude < channels, angle < channels else { throw Failure.invalid("coupling") }
					m.coupling.append((magnitude, angle))
				}
			}
			guard b.read(2) == 0 else { throw Failure.invalid("mapping reserved") }
			m.mux = [Int](repeating: 0, count: channels)
			if m.submaps > 1 {
				for c in 0..<channels {
					m.mux[c] = b.read(4)
					guard m.mux[c] < m.submaps else { throw Failure.invalid("mux") }
				}
			}
			for _ in 0..<m.submaps {
				_ = b.read(8)
				let f = b.read(8), r = b.read(8)
				guard f < floors.count, r < residues.count else { throw Failure.invalid("submap") }
				m.floors.append(f)
				m.residues.append(r)
			}
			mappings.append(m)
		}
		for _ in 0..<b.read(6) + 1 {
			let long = b.flag()
			guard b.read(16) == 0, b.read(16) == 0 else { throw Failure.invalid("mode") }
			let mapping = b.read(8)
			guard mapping < mappings.count else { throw Failure.invalid("mode mapping") }
			modes.append((long, mapping))
		}
		guard b.flag(), !b.ended else { throw Failure.invalid("setup framing") }
	}

	private func readFloor(_ b: inout VorbisBits) throws -> Floor {
		var f = Floor()
		let partitions = b.read(5)
		f.classOfPartition = (0..<partitions).map { _ in b.read(4) }
		let classes = (f.classOfPartition.max() ?? -1) + 1
		for _ in 0..<classes {
			f.classDimensions.append(b.read(3) + 1)
			let sub = b.read(2)
			f.classSubclasses.append(sub)
			f.classMasterbook.append(sub > 0 ? b.read(8) : 0)
			var row: [Int] = []
			for _ in 0..<1 << sub { row.append(b.read(8) - 1) }
			f.subclassBooks.append(row)
			if sub > 0, f.classMasterbook.last ?? 0 >= books.count { throw Failure.invalid("floor master book") }
			if row.contains(where: { $0 >= books.count }) { throw Failure.invalid("floor book") }
		}
		f.multiplier = b.read(2) + 1
		let rangeBits = b.read(4)
		f.xList = [0, 1 << rangeBits]
		for p in 0..<partitions { for _ in 0..<f.classDimensions[f.classOfPartition[p]] { f.xList.append(b.read(rangeBits)) } }
		guard f.xList.count <= 65, Set(f.xList).count == f.xList.count, !b.ended else { throw Failure.invalid("floor x list") }
		f.sortOrder = f.xList.indices.sorted { f.xList[$0] < f.xList[$1] }
		return f
	}

	// MARK: Packets

	/// Interleaved samples (L R C LFE Ls Rs ...) of one audio packet; the first packet gives none.
	func decode(_ packet: [UInt8]) throws -> [Float] {
		var b = VorbisBits(packet)
		guard !packet.isEmpty, !b.flag() else { return [] }
		let modeNumber = b.read(VorbisBits.ilog(modes.count - 1))
		guard modeNumber < modes.count else { return [] }
		let mode = modes[modeNumber]
		let n = blocksizes[mode.long ? 1 : 0]
		var previousLong = true, nextLong = true
		if mode.long {
			previousLong = b.flag()
			nextLong = b.flag()
		}
		let mapping = mappings[mode.mapping]
		let half = n / 2

		// Floors.
		var curves = [[Float]?](repeating: nil, count: channels)
		for ch in 0..<channels {
			let floor = floors[mapping.floors[mapping.mux[ch]]]
			curves[ch] = decodeFloor(floor, &b, half: half)
		}
		var noResidue = curves.map { $0 == nil }
		for c in mapping.coupling where !noResidue[c.magnitude] || !noResidue[c.angle] {
			noResidue[c.magnitude] = false
			noResidue[c.angle] = false
		}

		// Residue vectors by submap.
		var vectors = [[Float]](repeating: [Float](repeating: 0, count: half), count: channels)
		for s in 0..<mapping.submaps {
			let members = (0..<channels).filter { mapping.mux[$0] == s }
			let skip = members.map { noResidue[$0] }
			let decoded = decodeResidue(residues[mapping.residues[s]], &b, vectors: members.count, skip: skip, half: half)
			for (i, ch) in members.enumerated() { vectors[ch] = decoded[i] }
		}

		// Inverse coupling.
		for c in mapping.coupling.reversed() {
			for i in 0..<half {
				let m = vectors[c.magnitude][i], a = vectors[c.angle][i]
				var newM = m, newA = a
				if m > 0 {
					if a > 0 { newA = m - a } else { newA = m; newM = m + a }
				} else {
					if a > 0 { newA = m + a } else { newA = m; newM = m - a }
				}
				vectors[c.magnitude][i] = newM
				vectors[c.angle][i] = newA
			}
		}

		// Spectrum, inverse MDCT, window.
		let window = self.window(n: n, long: mode.long, previousLong: previousLong, nextLong: nextLong)
		var blocks: [[Float]] = []
		for ch in 0..<channels {
			guard let curve = curves[ch] else {
				blocks.append([Float](repeating: 0, count: n))
				continue
			}
			var spectrum = vectors[ch]
			for i in 0..<half { spectrum[i] *= curve[i] }
			var y = imdct(spectrum)
			for i in 0..<n { y[i] *= window[i] }
			blocks.append(y)
		}

		// Overlap and add with the previous block.
		var out: [Float] = []
		if previousSize > 0 {
			let length = previousSize / 4 + n / 4
			out = [Float](repeating: 0, count: length * channels)
			for (o, ch) in order.enumerated() {
				for k in 0..<length {
					let p = previousSize / 2 + k, c = n / 4 - previousSize / 4 + k
					var v: Float = 0
					if p < previousSize { v += previous[ch][p] }
					if c >= 0, c < n { v += blocks[ch][c] }
					out[k * channels + o] = v
				}
			}
		}
		previous = blocks
		previousSize = n
		return out
	}

	private func window(n: Int, long: Bool, previousLong: Bool, nextLong: Bool) -> [Float] {
		let key = n << 2 | (long && !previousLong ? 1 : 0) | (long && !nextLong ? 2 : 0)
		if let w = windows[key] { return w }
		let short = blocksizes[0]
		var leftStart = 0, leftEnd = n / 2, leftN = n / 2
		if long, !previousLong {
			leftStart = n / 4 - short / 4
			leftEnd = n / 4 + short / 4
			leftN = short / 2
		}
		var rightStart = n / 2, rightEnd = n, rightN = n / 2
		if long, !nextLong {
			rightStart = n * 3 / 4 - short / 4
			rightEnd = n * 3 / 4 + short / 4
			rightN = short / 2
		}
		var w = [Float](repeating: 0, count: n)
		for i in leftStart..<leftEnd {
			let s = sin((Double(i - leftStart) + 0.5) / Double(leftN) * .pi / 2)
			w[i] = Float(sin(.pi / 2 * s * s))
		}
		for i in leftEnd..<rightStart { w[i] = 1 }
		for i in rightStart..<rightEnd {
			let s = sin((Double(i - rightStart) + 0.5) / Double(rightN) * .pi / 2 + .pi / 2)
			w[i] = Float(sin(.pi / 2 * s * s))
		}
		windows[key] = w
		return w
	}

	// MARK: Floor 1

	/// The floor curve of one channel, nil when the channel is silent in this packet.
	private func decodeFloor(_ f: Floor, _ b: inout VorbisBits, half: Int) -> [Float]? {
		guard b.flag() else { return nil }
		let range = [256, 128, 86, 64][f.multiplier - 1]
		var y = [Int](repeating: 0, count: f.xList.count)
		y[0] = b.read(VorbisBits.ilog(range - 1))
		y[1] = b.read(VorbisBits.ilog(range - 1))
		var offset = 2
		for p in f.classOfPartition.indices {
			let c = f.classOfPartition[p]
			let dim = f.classDimensions[c], bits = f.classSubclasses[c]
			var value = 0
			if bits > 0 { value = books[f.classMasterbook[c]].scalar(&b) }
			for j in 0..<dim {
				let book = f.subclassBooks[c][value & (1 << bits - 1)]
				value >>= bits
				if book >= 0 { y[offset + j] = max(books[book].scalar(&b), 0) } else { y[offset + j] = 0 }
			}
			offset += dim
		}
		guard !b.ended else { return nil }
		// Step 1: the amplitudes.
		var step2 = [Bool](repeating: false, count: y.count)
		step2[0] = true
		step2[1] = true
		var final = y
		for i in 2..<y.count {
			let (lo, hi) = Self.neighbors(f.xList, i)
			let predicted = Self.renderPoint(f.xList[lo], final[lo], f.xList[hi], final[hi], f.xList[i])
			let value = y[i]
			let highroom = range - predicted, lowroom = predicted
			let room = highroom < lowroom ? highroom * 2 : lowroom * 2
			if value != 0 {
				step2[lo] = true
				step2[hi] = true
				step2[i] = true
				if value >= room {
					final[i] = highroom > lowroom ? value - lowroom + predicted : predicted - value + highroom - 1
				} else {
					final[i] = value % 2 == 1 ? predicted - (value + 1) / 2 : predicted + value / 2
				}
			} else {
				step2[i] = false
				final[i] = predicted
			}
		}
		for i in final.indices { final[i] = min(max(final[i], 0), range - 1) }
		// Step 2: the lines.
		var floor = [Int](repeating: 0, count: half)
		var hx = 0, lx = 0
		var ly = final[f.sortOrder[0]] * f.multiplier
		var hy = ly
		for k in 1..<f.sortOrder.count {
			let i = f.sortOrder[k]
			guard step2[i] else { continue }
			hy = final[i] * f.multiplier
			hx = f.xList[i]
			Self.renderLine(lx, ly, hx, hy, &floor)
			lx = hx
			ly = hy
		}
		if hx < half { Self.renderLine(hx, hy, half, hy, &floor) }
		return floor.map { VorbisTables.inverseDB[min(max($0, 0), 255)] }
	}

	private static func neighbors(_ v: [Int], _ x: Int) -> (Int, Int) {
		var lo = 0, hi = 1
		var best = -1, worst = Int.max
		for n in 0..<x {
			if v[n] < v[x], v[n] > best {
				best = v[n]
				lo = n
			}
			if v[n] > v[x], v[n] < worst {
				worst = v[n]
				hi = n
			}
		}
		return (lo, hi)
	}

	private static func renderPoint(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ x: Int) -> Int {
		let dy = y1 - y0, adx = x1 - x0
		let off = abs(dy) * (x - x0) / adx
		return dy < 0 ? y0 - off : y0 + off
	}

	private static func renderLine(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ v: inout [Int]) {
		let dy = y1 - y0, adx = x1 - x0
		guard adx > 0 else { return }
		let base = dy / adx
		let sy = dy < 0 ? base - 1 : base + 1
		var ady = abs(dy) - abs(base) * adx
		var y = y0, err = 0
		if x0 < v.count { v[x0] = y }
		ady = max(ady, 0)
		for x in x0 + 1..<min(x1, v.count) {
			err += ady
			if err >= adx {
				err -= adx
				y += sy
			} else {
				y += base
			}
			v[x] = y
		}
	}

	// MARK: Residue

	private func decodeResidue(_ r: Residue, _ b: inout VorbisBits, vectors count: Int, skip: [Bool], half: Int) -> [[Float]] {
		let silence = [[Float]](repeating: [Float](repeating: 0, count: half), count: count)
		let size = r.type == 2 ? half * count : half
		let begin = min(r.begin, size), end = min(r.end, size)
		let toRead = end - begin
		guard toRead > 0, count > 0 else { return silence }
		// Residue 2 decodes one long vector for all channels.
		if r.type == 2, skip.allSatisfy({ $0 }) { return silence }
		let vectorCount = r.type == 2 ? 1 : count
		var work = [[Float]](repeating: [Float](repeating: 0, count: size), count: vectorCount)
		let classBook = books[r.classbook]
		let wordsPerCodeword = classBook.dimensions
		let partitions = toRead / r.partitionSize
		var classes = [[Int]](repeating: [Int](repeating: 0, count: partitions + wordsPerCodeword), count: vectorCount)
		for pass in 0..<8 {
			var partition = 0
			while partition < partitions {
				if pass == 0 {
					for j in 0..<vectorCount where r.type == 2 || !skip[j] {
						var temp = classBook.scalar(&b)
						if temp < 0 { return finish(r, work, count: count, half: half) }
						for i in stride(from: wordsPerCodeword - 1, through: 0, by: -1) {
							classes[j][i + partition] = temp % r.classifications
							temp /= r.classifications
						}
					}
				}
				var i = 0
				while i < wordsPerCodeword, partition < partitions {
					for j in 0..<vectorCount where r.type == 2 || !skip[j] {
						let book = r.books[classes[j][partition]][pass]
						guard book >= 0 else { continue }
						if !decodePartition(books[book], &b, &work[j], offset: begin + partition * r.partitionSize, size: r.partitionSize, interleaved: r.type == 0) {
							return finish(r, work, count: count, half: half)
						}
					}
					partition += 1
					i += 1
				}
			}
		}
		return finish(r, work, count: count, half: half)
	}

	private func finish(_ r: Residue, _ work: [[Float]], count: Int, half: Int) -> [[Float]] {
		guard r.type == 2 else { return work }
		var out = [[Float]](repeating: [Float](repeating: 0, count: half), count: count)
		for i in 0..<half { for j in 0..<count { out[j][i] = work[0][i * count + j] } }
		return out
	}

	/// Adds the vectors of one partition; false when the packet ends.
	private func decodePartition(_ book: VorbisCodebook, _ b: inout VorbisBits, _ v: inout [Float], offset: Int, size: Int, interleaved: Bool) -> Bool {
		let dim = book.dimensions
		let steps = size / dim
		for s in 0..<steps {
			let entry = book.scalar(&b)
			guard entry >= 0, !book.vectors.isEmpty else { return false }
			for j in 0..<dim {
				let index = interleaved ? offset + s + j * steps : offset + s * dim + j
				if index < v.count { v[index] += book.vectors[entry * dim + j] }
			}
		}
		return true
	}

	// MARK: Inverse MDCT

	private func imdct(_ x: [Float]) -> [Float] {
		let m = x.count
		if dct[m] == nil { dct[m] = vDSP.DCT(count: m, transformType: .IV) }
		guard let transform = dct[m] else { return [Float](repeating: 0, count: 2 * m) }
		let y = transform.transform(x)
		var out = [Float](repeating: 0, count: 2 * m)
		let scale: Float = 1 // the floor curve and residue are scaled so that the plain inverse transform has unit gain
		for i in 0..<m / 2 { out[i] = y[i + m / 2] * scale }
		for i in m / 2..<3 * m / 2 { out[i] = -y[3 * m / 2 - 1 - i] * scale }
		for i in 3 * m / 2..<2 * m { out[i] = -y[i - 3 * m / 2] * scale }
		return out
	}
}
