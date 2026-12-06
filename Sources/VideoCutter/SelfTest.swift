import Foundation

/// Headless check of the media pipeline: `VideoCutter --selftest <video> <outdir>`.
/// Probes, detects scenes, builds the playback proxy and exports every segment, printing the results.
enum SelfTest {
    static var arguments: (URL, URL)? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest"), args.count > i + 2 else { return nil }
        return (URL(fileURLWithPath: args[i + 1]), URL(fileURLWithPath: args[i + 2], isDirectory: true))
    }

    static func run(input: URL, outDir: URL) async -> Int32 {
        do {
            let info = try await MediaService.probe(input)
            print("info:", info)
            let edits = try await MediaService.analyze(input, info: info, threshold: 10, removeJunk: true) { _ in }
            print("junk:", edits.junk.map { String(format: "%.3f–%.3f", $0.lowerBound, $0.upperBound) })
            print("cuts:", edits.cuts)
            print("discarded:", edits.discarded)
            let proxy = try await MediaService.playableURL(for: input, info: info) { _ in }
            print("playable:", proxy.path)
            let frame = try await MediaService.frame(input, at: 0)
            print("thumbnail:", frame?.size as Any)
            let segments = zip(MediaService.segments(cuts: edits.cuts, info: info), edits.discarded)
                .filter { !$0.1 }.map(\.0)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let renamed = outDir.appendingPathComponent(input.lastPathComponent)
            let outputs = MediaService.outputURLs(for: renamed, count: segments.count)
            try FileManager.default.createDirectory(at: MediaService.outputFolder(for: renamed),
                                                    withIntermediateDirectories: true)
            for (segment, output) in zip(segments, outputs) {
                try await MediaService.exportSegment(input, info: info, segment: segment, to: output) { _ in }
                print(String(format: "saved %@  %.3f–%.3f", output.path.replacingOccurrences(of: outDir.path + "/", with: ""), segment.start, segment.end))
            }
            return 0
        } catch {
            print("error:", error.localizedDescription)
            return 1
        }
    }
}
