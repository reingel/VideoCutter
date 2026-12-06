import AppKit
import AVFoundation
import CryptoKit
import Foundation

struct VideoInfo: Sendable {
    var duration: Double
    var fps: Double
    var width: Int
    var height: Int
    var interlaced: Bool
    var bitRate: Int?
    var hasAudio: Bool
    /// Container start time. ffmpeg-derived times are relative to it; AVPlayer's are not.
    var startTime: Double

    var aspect: Double { height > 0 ? Double(width) / Double(height) : 4.0 / 3.0 }
    var frameDuration: Double { fps > 0 ? 1.0 / fps : 1.0 / 30.0 }
}

struct Segment: Sendable {
    var start: Double
    var end: Double
    var duration: Double { end - start }
}

enum MediaService {
    /// Keep source timestamps untouched when re-encoding. Without these, ffmpeg snaps frames onto a
    /// 1/fps grid (old .asf files use millisecond timestamps), which duplicates frames and shifts
    /// boundaries by a frame, both in exported segments and in the playback proxy.
    static let exactTimestamps = ["-fps_mode", "passthrough", "-enc_time_base:v", "1:90000",
                                  "-video_track_timescale", "90000"]

    // MARK: Probe

    static func probe(_ url: URL) async throws -> VideoInfo {
        let result = try await FFmpeg.run("ffprobe", [
            "-v", "error", "-print_format", "json", "-show_format", "-show_streams", url.path,
        ])
        guard let json = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
            throw FFmpegError.failed(tool: "ffprobe", status: 0, message: "출력을 해석할 수 없습니다.")
        }
        let format = json["format"] as? [String: Any] ?? [:]
        let streams = json["streams"] as? [[String: Any]] ?? []
        guard let video = streams.first(where: { $0["codec_type"] as? String == "video" }) else {
            throw FFmpegError.failed(tool: "ffprobe", status: 0, message: "비디오 스트림이 없습니다.")
        }
        func num(_ any: Any?) -> Double? {
            if let s = any as? String { return Double(s) }
            return (any as? NSNumber)?.doubleValue
        }
        func rate(_ any: Any?) -> Double? {
            guard let s = any as? String else { return nil }
            let parts = s.split(separator: "/").compactMap { Double($0) }
            guard parts.count == 2, parts[1] != 0, parts[0] > 0 else { return nil }
            return parts[0] / parts[1]
        }
        let duration = num(format["duration"]) ?? num(video["duration"]) ?? 0
        var fps = rate(video["avg_frame_rate"]) ?? rate(video["r_frame_rate"]) ?? 30
        if fps > 120 { fps = rate(video["r_frame_rate"]) ?? 30 }
        let fieldOrder = video["field_order"] as? String ?? "unknown"
        return VideoInfo(
            duration: duration,
            fps: fps,
            width: video["width"] as? Int ?? 0,
            height: video["height"] as? Int ?? 0,
            interlaced: ["tt", "bb", "tb", "bt"].contains(fieldOrder),
            bitRate: num(format["bit_rate"]).map { Int($0) },
            hasAudio: streams.contains { $0["codec_type"] as? String == "audio" },
            startTime: num(format["start_time"]) ?? 0
        )
    }

    // MARK: Still images

    static func frame(_ url: URL, at time: Double, height: Int? = nil) async throws -> NSImage? {
        var args = ["-hide_banner", "-v", "error"]
        if time > 0 { args += ["-ss", String(format: "%.3f", time)] }
        args += ["-i", url.path, "-frames:v", "1", "-an"]
        if let height { args += ["-vf", "scale=-2:\(height)"] }
        args += ["-f", "image2pipe", "-vcodec", height == nil ? "png" : "mjpeg", "-q:v", "3", "-"]
        let result = try await FFmpeg.run("ffmpeg", args)
        return result.stdout.isEmpty ? nil : NSImage(data: result.stdout)
    }

    static func timelineFrameTime(_ i: Int, count: Int, duration: Double) -> Double {
        max(0, min(duration - 0.05, (Double(i) + 0.5) * duration / Double(count)))
    }

    /// Extracts `count` evenly spaced timeline frames, several at a time, reporting each as it arrives.
    static func timelineFrames(_ url: URL, duration: Double, count: Int, height: Int,
                               onFrame: @escaping @MainActor (Int, NSImage) -> Void) async throws {
        let parallel = 4
        try await withThrowingTaskGroup(of: (Int, NSImage?).self) { group in
            var next = 0
            func addNext() {
                let i = next
                next += 1
                let t = timelineFrameTime(i, count: count, duration: duration)
                group.addTask { (i, try? await frame(url, at: t, height: height)) }
            }
            while next < min(parallel, count) { addNext() }
            while let (i, image) = try await group.next() {
                if let image { await onFrame(i, image) }
                if next < count { addNext() }
            }
        }
    }

    // MARK: Scene analysis

    /// One decoding pass: scene changes (scdet) and, on a 64x48 point-sampled gray copy, the
    /// per-frame statistics used to find solid-color and noise gaps between takes.
    static func analyze(_ url: URL, info: VideoInfo, threshold: Double, removeJunk: Bool,
                        minSegment: Double = 1.0,
                        onProgress: @escaping @Sendable (Double) -> Void) async throws -> EditList {
        let w = SceneAnalyzer.sampleWidth, h = SceneAnalyzer.sampleHeight
        let graph = "[0:v:0]split=2[a][b];"
            + "[a]scale=320:-2,scdet=threshold=\(String(format: "%.1f", threshold)),nullsink;"
            + "[b]scale=\(w):\(h):flags=neighbor,format=gray,showinfo[g]"
        let args = ["-hide_banner", "-nostats", "-i", url.path, "-filter_complex", graph,
                    "-map", "[g]", "-fps_mode", "passthrough", "-f", "rawvideo", "pipe:1"]
        let collector = FrameStatCollector()
        let duration = info.duration
        _ = try await FFmpeg.run("ffmpeg", args,
                                 onStdoutData: { collector.feed($0) },
                                 onStderrLine: { line in
                                     if let t = collector.stderrLine(line), duration > 0 {
                                         onProgress(min(1, t / duration))
                                     }
                                 })
        let junk = removeJunk ? SceneAnalyzer.junkRanges(collector.frames, duration: duration) : []
        return SceneAnalyzer.editList(sceneCuts: collector.sceneCuts, junk: junk,
                                      duration: duration, minSegment: minSegment)
    }

    // MARK: Export

    /// Splits `bounds` (cut times) into segments. A cut time is the first frame of the next take,
    /// so boundaries are pulled back by a quarter frame to land safely between two frames.
    static func segments(cuts: [Double], info: VideoInfo) -> [Segment] {
        let q = info.frameDuration * 0.25
        let inner = cuts.sorted().map { max(0, $0 - q) }
        let bounds = [0.0] + inner + [info.duration]
        return zip(bounds, bounds.dropFirst()).map { Segment(start: $0, end: $1) }
    }

    /// Parts are saved in a folder named after the source, next to it: `holiday.asf` → `holiday/`.
    static func outputFolder(for source: URL) -> URL {
        source.deletingLastPathComponent()
            .appendingPathComponent(source.deletingPathExtension().lastPathComponent, isDirectory: true)
    }

    static func outputURLs(for source: URL, count: Int) -> [URL] {
        let dir = outputFolder(for: source)
        let base = source.deletingPathExtension().lastPathComponent
        // Zero-padded (01, 02, … 10, 11) so the files sort in order; wider past 99.
        let digits = max(2, String(max(1, count)).count)
        return (1...max(1, count)).map {
            dir.appendingPathComponent("\(base)_\(String(format: "%0\(digits)d", $0)).mp4")
        }
    }

    /// Audio bitrate of saved parts.
    static let exportAudioRate = 128_000

    /// Highest video bitrate of a saved part (nil when the source's rate is unknown).
    /// H.264 needs less than the old codecs (WMV, MPEG-2) for the same picture; 85 % of the source's
    /// total rate also leaves room for the audio.
    static func videoRateCap(_ info: VideoInfo) -> Int? {
        guard let rate = info.bitRate, rate > 0 else { return nil }
        return max(500_000, rate * 85 / 100)
    }

    /// Upper bound of a saved part's size in bytes: CRF usually stays below the cap, so real files
    /// are often smaller (much smaller for clean H.264 sources). Nil when the source rate is unknown.
    static func maxExportSize(_ info: VideoInfo, duration: Double) -> Int64? {
        guard let cap = videoRateCap(info) else { return nil }
        let bitsPerSecond = Double(cap + (info.hasAudio ? exportAudioRate : 0))
        return Int64(bitsPerSecond * max(0, duration) / 8 * 1.01)  // + ~1 % container overhead
    }

    static func exportSegment(_ url: URL, info: VideoInfo, segment: Segment, to output: URL,
                              onTime: @escaping @Sendable (Double) -> Void) async throws {
        var filters: [String] = []
        if info.interlaced { filters.append("yadif") }
        filters.append("scale=trunc(iw/2)*2:trunc(ih/2)*2")
        // Quality-based x264 (CRF 18, visually lossless), capped at the source's bitrate so a part is
        // never larger per second than the original. A fixed bitrate made old low-rate files grow
        // several times over. The hardware encoder is only a fallback (fixed rate, less efficient).
        let cap = videoRateCap(info)

        func args(hardware: Bool) -> [String] {
            var a = ["-y"]
            if segment.start > 0 { a += ["-ss", String(format: "%.4f", segment.start)] }
            a += ["-i", url.path, "-t", String(format: "%.4f", segment.duration),
                  "-map", "0:v:0", "-vf", filters.joined(separator: ",")]
            if hardware {
                a += ["-c:v", "h264_videotoolbox", "-b:v", "\(cap ?? 4_000_000)"]
            } else {
                a += ["-c:v", "libx264", "-crf", "18", "-preset", "medium"]
                if let cap { a += ["-maxrate", "\(cap)", "-bufsize", "\(cap * 2)"] }
            }
            a += ["-pix_fmt", "yuv420p"] + exactTimestamps
            if info.hasAudio {
                a += ["-map", "0:a:0", "-c:a", "aac", "-b:a", "\(exportAudioRate)"]
            }
            a += ["-movflags", "+faststart", output.path]
            return a
        }

        do {
            do {
                _ = try await FFmpeg.runWithProgress(args(hardware: false), onTime: onTime)
            } catch let error as FFmpegError {
                // ffmpeg built without libx264: fall back to the hardware encoder.
                if case .notFound = error { throw error }
                _ = try await FFmpeg.runWithProgress(args(hardware: true), onTime: onTime)
            }
        } catch {
            try? FileManager.default.removeItem(at: output)  // don't leave a truncated file behind
            throw error
        }
    }

    // MARK: Playback proxy

    /// Returns a URL AVPlayer can play: the source itself when possible, otherwise a cached H.264 proxy.
    static func playableURL(for url: URL, info: VideoInfo,
                            onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        // Play the source directly only when its timeline matches ffmpeg's (container starts at 0).
        if url.pathExtension.lowercased() != "asf", abs(info.startTime) < 0.001 {
            let asset = AVURLAsset(url: url)
            if (try? await asset.load(.isPlayable)) == true,
               let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty {
                return url
            }
        }

        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VideoCutter", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let key = "v2|\(url.path)|\(attrs?[.size] ?? 0)|\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let proxy = cacheDir.appendingPathComponent("\(hash).mp4")
        if FileManager.default.fileExists(atPath: proxy.path) { return proxy }

        let temp = cacheDir.appendingPathComponent("\(hash).part.mp4")
        var args = ["-y", "-i", url.path, "-map", "0:v:0",
                    "-vf", "scale=-2:'min(480,ih)'" + (info.interlaced ? ",yadif" : ""),
                    "-c:v", "h264_videotoolbox", "-b:v", "2500k", "-g", "15", "-pix_fmt", "yuv420p"]
            + exactTimestamps
        if info.hasAudio { args += ["-map", "0:a:0", "-c:a", "aac", "-b:a", "128k"] }
        args.append(temp.path)
        let duration = info.duration
        do {
            _ = try await FFmpeg.runWithProgress(args) { t in
                onProgress(duration > 0 ? min(1, t / duration) : 0)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        try FileManager.default.moveItem(at: temp, to: proxy)
        return proxy
    }
}
