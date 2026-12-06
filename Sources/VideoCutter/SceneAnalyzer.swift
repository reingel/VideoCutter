import Foundation

/// Result of the Cut analysis: cut times plus, for each resulting segment, whether it is junk
/// (solid color or noise between takes) that should not be saved.
struct EditList: Sendable {
    var cuts: [Double]
    var discarded: [Bool]   // count == cuts.count + 1
    var junk: [ClosedRange<Double>]
}

/// Per-frame measurements on a tiny point-sampled grayscale frame.
struct FrameStat: Sendable {
    var time: Double
    var std: Double        // spatial standard deviation of luma
    var spatial: Double    // mean |horizontal neighbour difference|
    var temporal: Double   // mean |difference to previous frame|

    /// Solid color / blank screen: almost no spatial variation.
    var isSolid: Bool { std < 6 }

    /// Snow / static: neighbouring samples and consecutive frames differ about as much as the whole
    /// frame varies (for independent noise the expected ratio is ~1.13; real pictures stay well below).
    var isNoise: Bool { std > 10 && spatial / std > 0.8 && temporal / std > 0.8 }

    var isJunk: Bool { isSolid || isNoise }
}

enum SceneAnalyzer {
    static let sampleWidth = 64
    static let sampleHeight = 48

    /// Junk shorter than this is ignored (a single dark frame inside a take is not a gap).
    static let minJunk = 0.15
    /// Good material shorter than this between two junk runs is treated as junk too.
    static let minKeepBetweenJunk = 0.5

    static func stats(of frame: UnsafeRawBufferPointer, previous: [UInt8]?) -> (std: Double, spatial: Double, temporal: Double) {
        let w = sampleWidth, h = sampleHeight, n = w * h
        let p = frame.bindMemory(to: UInt8.self)
        var sum = 0, sumSq = 0, spatial = 0, temporal = 0
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                let v = Int(p[row + x])
                sum += v
                sumSq += v * v
                if x > 0 { spatial += abs(v - Int(p[row + x - 1])) }
            }
        }
        if let previous {
            for i in 0..<n { temporal += abs(Int(p[i]) - Int(previous[i])) }
        }
        let mean = Double(sum) / Double(n)
        let variance = max(0, Double(sumSq) / Double(n) - mean * mean)
        return (variance.squareRoot(),
                Double(spatial) / Double(h * (w - 1)),
                previous == nil ? 0 : Double(temporal) / Double(n))
    }

    /// Groups consecutive junk frames into time ranges [first junk frame, first good frame after it).
    static func junkRanges(_ frames: [FrameStat], duration: Double) -> [ClosedRange<Double>] {
        var ranges: [ClosedRange<Double>] = []
        var start: Double?
        for (i, f) in frames.enumerated() {
            if f.isJunk {
                if start == nil { start = f.time }
            } else if let s = start {
                ranges.append(s...f.time)
                start = nil
            }
            if i == frames.count - 1, let s = start { ranges.append(s...duration) }
        }
        // Bridge short good gaps between junk runs, then drop runs too short to matter.
        var merged: [ClosedRange<Double>] = []
        for r in ranges {
            if let last = merged.last, r.lowerBound - last.upperBound < minKeepBetweenJunk {
                merged[merged.count - 1] = last.lowerBound...r.upperBound
            } else {
                merged.append(r)
            }
        }
        return merged.filter { $0.upperBound - $0.lowerBound >= minJunk }
    }

    /// Combines scene-change cuts with junk ranges. Junk boundaries become cuts and the segments
    /// inside them are marked discarded; scene cuts inside or right next to junk are dropped
    /// (noise produces a "scene change" on nearly every frame).
    static func editList(sceneCuts: [Double], junk: [ClosedRange<Double>], duration: Double,
                         minSegment: Double) -> EditList {
        let edge = 0.02
        var junkCuts: [Double] = []
        for r in junk {
            if r.lowerBound > edge { junkCuts.append(r.lowerBound) }
            if r.upperBound < duration - edge { junkCuts.append(r.upperBound) }
        }
        let nearJunk: (Double) -> Bool = { t in
            junk.contains { t >= $0.lowerBound - minSegment && t <= $0.upperBound + minSegment }
        }
        var cuts = junkCuts
        for t in sceneCuts.sorted() where !nearJunk(t) {
            if cuts.allSatisfy({ abs($0 - t) >= minSegment }), t >= minSegment, duration - t >= minSegment {
                cuts.append(t)
            }
        }
        cuts.sort()
        let bounds = [0.0] + cuts + [duration]
        let discarded = zip(bounds, bounds.dropFirst()).map { a, b in
            let mid = (a + b) / 2
            return junk.contains { $0.contains(mid) }
        }
        return EditList(cuts: cuts, discarded: discarded, junk: junk)
    }
}

/// Accumulates raw gray frames from ffmpeg's stdout and frame times from showinfo on stderr.
final class FrameStatCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let frameSize = SceneAnalyzer.sampleWidth * SceneAnalyzer.sampleHeight
    private var buffer = Data()
    private var previous: [UInt8]?
    private var measured: [(std: Double, spatial: Double, temporal: Double)] = []
    private var times: [Double] = []
    private(set) var sceneCuts: [Double] = []

    func feed(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(chunk)
        var offset = 0
        while buffer.count - offset >= frameSize {
            let frame = buffer.subdata(in: (buffer.startIndex + offset)..<(buffer.startIndex + offset + frameSize))
            let current = [UInt8](frame)
            current.withUnsafeBytes { measured.append(SceneAnalyzer.stats(of: $0, previous: previous)) }
            previous = current
            offset += frameSize
        }
        if offset > 0 { buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset)) }
    }

    /// Returns the latest frame time seen, for progress.
    @discardableResult
    func stderrLine(_ line: String) -> Double? {
        if let t = Self.number(after: "lavfi.scd.time:", in: line) {
            lock.lock(); sceneCuts.append(t); lock.unlock()
            return nil
        }
        guard line.contains("showinfo"), line.contains(" n:"),
              let t = Self.number(after: "pts_time:", in: line) else { return nil }
        lock.lock(); times.append(t); lock.unlock()
        return t
    }

    var frames: [FrameStat] {
        lock.lock(); defer { lock.unlock() }
        return zip(times, measured).map { FrameStat(time: $0, std: $1.std, spatial: $1.spatial, temporal: $1.temporal) }
    }

    private static func number(after key: String, in line: String) -> Double? {
        guard let r = line.range(of: key) else { return nil }
        let rest = line[r.upperBound...].drop { $0 == " " }
        return Double(rest.prefix { $0.isNumber || $0 == "." || $0 == "-" })
    }
}
