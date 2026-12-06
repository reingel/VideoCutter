import Foundation

/// The split of a video, kept next to it as `<file name>.videocutter.json`
/// (e.g. `holiday.asf.videocutter.json`), so the same file can be opened and re-split later.
struct Sidecar: Codable {
    var version = 1
    /// Cut times in seconds (the first frame of each new take).
    var cuts: [Double]
    /// One flag per segment (cuts.count + 1): true = not saved.
    var discarded: [Bool]
    var threshold: Double
    var removeJunk: Bool
    /// True once the cuts were changed by hand (Cut asks before replacing them).
    var edited: Bool
    /// Playhead position (seconds), restored on open.
    var position: Double?
    /// Names of the files written by the last Save, for reference.
    var outputs: [String]?
}

enum SidecarStore {
    static func url(for video: URL) -> URL {
        video.deletingLastPathComponent().appendingPathComponent(video.lastPathComponent + ".videocutter.json")
    }

    static func load(for video: URL) -> Sidecar? {
        guard let data = try? Data(contentsOf: url(for: video)) else { return nil }
        return try? JSONDecoder().decode(Sidecar.self, from: data)
    }

    static func save(_ sidecar: Sidecar, for video: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(sidecar).write(to: url(for: video), options: .atomic)
    }
}
