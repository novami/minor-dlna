import Foundation

// Command line front end of the app's own media code, for Scripts/benchmark.py:
//   native-tool probe FILE        prints the probe result as JSON
//   native-tool ts FILE [SECONDS] writes the file as MPEG-TS to standard output, from the keyframe at or before SECONDS
let args = CommandLine.arguments
guard args.count >= 3 else { exit(2) }
do {
	switch args[1] {
	case "probe":
		let i = try MediaProbe.probe(path: args[2]).probeInfo
		print("{\"container\":\"\(i.container ?? "")\",\"duration\":\(i.durationMs ?? 0),\"video\":\"\(i.videoCodec ?? "")\",\"audio\":\"\(i.audioCodec ?? "")\"}")
	case "ts":
		let reader = try MediaProbe.reader(path: args[2])
		if args.count > 3, let t = Double(args[3]), t > 0 { _ = try reader.seek(to: t) }
		let remux = try TSRemuxer(source: reader)
		let out = FileHandle.standardOutput
		while let chunk = try remux.next() { try out.write(contentsOf: chunk) }
	default:
		exit(2)
	}
} catch {
	FileHandle.standardError.write(Data("\(error)\n".utf8))
	exit(1)
}
