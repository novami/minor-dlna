import Foundation

// Command line front end of the app's own media code, for Scripts/benchmark.py:
//   native-tool probe FILE        prints the probe result as JSON
//   native-tool ts FILE [SECONDS] [aac|ac3|copy] [h264|sdr] writes the file as MPEG-TS to standard output, from the keyframe at or before SECONDS
//   native-tool mp4 FILE [SECONDS] [FRAGMENT] writes it as fragmented MP4, a fragment lasting FRAGMENT seconds at least
let args = CommandLine.arguments
guard args.count >= 3 else { exit(2) }
do {
	switch args[1] {
	case "probe":
		let i = try MediaProbe.probe(path: args[2]).probeInfo
		print("{\"container\":\"\(i.container ?? "")\",\"duration\":\(i.durationMs ?? 0),\"video\":\"\(i.videoCodec ?? "")\",\"audio\":\"\(i.audioCodec ?? "")\"}")
	case "ts":
		var reader = try MediaProbe.reader(path: args[2])
		if args.count > 3, let t = Double(args[3]), t > 0 { _ = try reader.seek(to: t) }
		if args.count > 4, args[4] == "aac" || args[4] == "ac3", reader.file.firstAudio != nil {
			guard let converted = TranscodedSource(inner: reader, target: args[4] == "aac" ? .aac : .ac3) else { throw ContainerError.unsupported }
			reader = converted
		}
		if args.count > 5, args[5] == "h264" || args[5] == "sdr" {
			guard let converted = VideoConvertedSource(inner: reader, sdr: args[5] == "sdr") else { throw ContainerError.unsupported }
			reader = converted
		}
		let remux = try TSRemuxer(source: reader)
		let out = FileHandle.standardOutput
		while let chunk = try remux.next() { try out.write(contentsOf: chunk) }
	case "mp4":
		let reader = try MediaProbe.reader(path: args[2])
		if args.count > 3, let t = Double(args[3]), t > 0 { _ = try reader.seek(to: t) }
		let remux = try FMP4Remuxer(source: reader, minDuration: args.count > 4 ? Double(args[4]) ?? 0 : 0)
		let out = FileHandle.standardOutput
		try out.write(contentsOf: remux.initSegment)
		while let f = try remux.next() { try out.write(contentsOf: f.data) }
	default:
		exit(2)
	}
} catch {
	FileHandle.standardError.write(Data("\(error)\n".utf8))
	exit(1)
}
