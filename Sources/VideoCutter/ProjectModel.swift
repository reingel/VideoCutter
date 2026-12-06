import AppKit
import Observation
import UniformTypeIdentifiers

/// A timeline thumbnail and the time it was taken at (image is nil while it is being extracted).
struct TimedFrame {
    var time: Double
    var image: NSImage?
}

extension Array where Element == TimedFrame {
    /// The image whose time is nearest to `t`, preferring frames inside `range` (so a segment never
    /// shows a picture from its neighbour). Assumes the array is sorted by time.
    ///
    /// Binary search, then walks outward in order of distance, so a lookup touches only the frames
    /// around `t` (the timeline does one per thumbnail cell).
    func image(near t: Double, within range: ClosedRange<Double>? = nil) -> NSImage? {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if self[mid].time < t { lo = mid + 1 } else { hi = mid }
        }
        var left = lo - 1, right = lo
        var fallback: NSImage?
        while left >= 0 || right < count {
            // Next nearest frame.
            let useLeft = right >= count || (left >= 0 && t - self[left].time <= self[right].time - t)
            let f = useLeft ? self[left] : self[right]
            if useLeft { left -= 1 } else { right += 1 }
            guard let range else {
                if let image = f.image { return image }
                continue
            }
            if range.contains(f.time) {
                if let image = f.image { return image }
            } else {
                if fallback == nil { fallback = f.image }
                // Past the range on both sides: nothing inside it has an image.
                let leftOut = left < 0 || self[left].time < range.lowerBound
                let rightOut = right >= count || self[right].time > range.upperBound
                if leftOut && rightOut, fallback != nil { return fallback }
            }
        }
        return fallback
    }
}

@Observable
@MainActor
final class ProjectModel {
    // Source
    private(set) var videoURL: URL?
    private(set) var info: VideoInfo?
    private(set) var thumbnail: NSImage?
    private(set) var frames: [TimedFrame] = []

    // Editing
    private(set) var cuts: [Double] = [] { didSet { updateBounds(); scheduleSidecarSave() } }
    /// One flag per segment (cuts.count + 1): discarded segments are not saved.
    private(set) var discarded: [Bool] = [false] { didSet { updateLabels(); scheduleSidecarSave() } }
    /// True once the cuts were changed by hand; Cut then asks before replacing them.
    private(set) var edited = false

    /// Segment bounds including the start and end: segment i is bounds[i]..<bounds[i + 1].
    /// Cached with `cuts` so timeline rows never rebuild it.
    private(set) var bounds: [Double] = [0, 0.001]
    /// Saved file number per segment ("01", "02", …), nil for discarded ones.
    private(set) var fileLabels: [String?] = ["01"]
    /// A typical short segment length (5th percentile, at least 0.5 s): the timeline gives segments
    /// this long room for their number, so one stray tiny segment does not multiply the rows.
    private(set) var shortSegment: Double = 1

    /// Playback mode: true = segment playback (pause at each cut line), false = continuous.
    var segmentMode: Bool {
        get { playback.segmentMode }
        set {
            playback.segmentMode = newValue
            UserDefaults.standard.set(newValue, forKey: "segmentMode")
        }
    }
    /// Detect solid-color / noise gaps between takes and discard them.
    var removeJunk = true
    var selectedCut: Int?
    var threshold: Double = 10
    private(set) var hasDetected = false

    // Status
    private(set) var busy: String?
    private(set) var progress: Double?
    private(set) var proxyProgress: Double?
    var errorMessage: String?
    var infoMessage: String?

    let playback = PlaybackController()

    // Timeline zoom: whole levels 1–4 (1 = the whole video on screen).
    private(set) var zoom: Double = 1
    /// The timeline's frame in window coordinates (AppKit, bottom-left origin), for ⌘-wheel zooming.
    @ObservationIgnored var timelineFrame: CGRect = .zero

    func setZoom(_ z: Double) {
        let range = TimelineView.zoomRange
        let level = min(max(z.rounded(), range.lowerBound), range.upperBound)
        if level != zoom { zoom = level }
    }

    /// Moves `steps` zoom levels (> 0 zooms in).
    func zoom(steps: Int) { setZoom(zoom + Double(steps)) }

    static let timelineFrameHeight = 90
    /// Cuts closer than this to each other (or the ends) are rejected.
    static let minGap = 0.2

    @ObservationIgnored private var mainTask: Task<Void, Never>?
    @ObservationIgnored private var proxyTask: Task<Void, Never>?
    @ObservationIgnored private var frameFillTask: Task<Void, Never>?
    @ObservationIgnored private var sidecarTask: Task<Void, Never>?
    /// Set while a file is being opened, so resetting and restoring do not write the sidecar.
    @ObservationIgnored private var restoring = false
    /// Output file names of the last Save, kept in the sidecar.
    @ObservationIgnored private var lastOutputs: [String]?

    init() {
        playback.segmentMode = UserDefaults.standard.bool(forKey: "segmentMode")
    }

    private func updateBounds() {
        let end = max(duration, 0.001)
        bounds = [0.0] + cuts + [end]
        let lengths = zip(bounds, bounds.dropFirst()).map { $1 - $0 }.sorted()
        shortSegment = max(lengths.isEmpty ? end : lengths[lengths.count / 20], 0.5)
        // Segment playback pauses on the first frame of the next take.
        playback.stops = cuts.map { $0 + frameDuration * 0.25 }
    }

    private func updateLabels() {
        let digits = max(2, String(max(1, discarded.filter { !$0 }.count)).count)
        var n = 0
        fileLabels = discarded.map { d in
            if d { return nil }
            n += 1
            return String(format: "%0\(digits)d", n)
        }
    }

    var duration: Double { info?.duration ?? 0 }
    var frameDuration: Double { info?.frameDuration ?? 1.0 / 30 }
    var isBusy: Bool { busy != nil }
    var segmentCount: Int { info == nil ? 0 : cuts.count + 1 }
    var keptCount: Int { info == nil ? 0 : discarded.filter { !$0 }.count }

    // MARK: Open

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        var types: [UTType] = [.mpeg4Movie]
        if let asf = UTType(filenameExtension: "asf") { types.append(asf) }
        panel.allowedContentTypes = types
        panel.message = "비디오 파일(.mp4, .asf)을 선택하세요"
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ url: URL) {
        guard FFmpeg.isAvailable else {
            errorMessage = FFmpegError.notFound("ffmpeg").errorDescription
            return
        }
        flushSidecar()  // the previous file's pending edits
        restoring = true
        mainTask?.cancel()
        proxyTask?.cancel()
        frameFillTask?.cancel()
        playback.unload()
        videoURL = url
        info = nil
        thumbnail = nil
        frames = []
        cuts = []
        discarded = [false]
        selectedCut = nil
        hasDetected = false
        edited = false
        lastOutputs = nil
        proxyProgress = nil

        runMain("영상 분석 중") { [self] in
            let info = try await MediaService.probe(url)
            guard info.duration > 0 else {
                throw FFmpegError.failed(tool: "ffprobe", status: 0, message: "영상 길이를 알 수 없습니다.")
            }
            self.info = info
            playback.duration = info.duration
            updateBounds()
            restoreSidecar(for: url, duration: info.duration)
            thumbnail = try await MediaService.frame(url, at: 0)
            startProxy(url: url, info: info)

            let count = min(300, max(40, Int(info.duration / 2)))  // enough detail when zoomed in
            frames = (0..<count).map { TimedFrame(time: MediaService.timelineFrameTime($0, count: count,
                                                                                     duration: info.duration)) }
            busy = "타임라인 생성 중"
            var done = 0
            try await MediaService.timelineFrames(url, duration: info.duration, count: count,
                                                  height: Self.timelineFrameHeight) { [weak self] i, image in
                guard let self, self.videoURL == url, i < self.frames.count else { return }
                self.frames[i].image = image
                done += 1
                self.progress = Double(done) / Double(count)
            }
        }
    }

    private func startProxy(url: URL, info: VideoInfo) {
        proxyTask?.cancel()
        proxyProgress = 0
        proxyTask = Task { [weak self] in
            do {
                let playable = try await MediaService.playableURL(for: url, info: info) { p in
                    Task { @MainActor in self?.proxyProgress = p }
                }
                guard let self, self.videoURL == url else { return }
                self.proxyProgress = nil
                self.playback.load(playable)
            } catch is CancellationError {
            } catch {
                guard let self, self.videoURL == url else { return }
                self.proxyProgress = nil
                self.errorMessage = "재생용 파일을 만들지 못했습니다.\n\(error.localizedDescription)"
            }
        }
    }

    // MARK: Cut detection

    func detectCuts() {
        guard let url = videoURL, let info else { return }
        if edited {
            let alert = NSAlert()
            alert.messageText = "손으로 고친 경계가 있습니다"
            alert.informativeText = "다시 분석하면 지금 경계와 저장/버림 표시를 모두 새로 만듭니다. 계속할까요?"
            alert.addButton(withTitle: "다시 분석")
            alert.addButton(withTitle: "취소")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let threshold = threshold
        let removeJunk = removeJunk
        runMain("구간 분석 중") { [self] in
            let edits = try await MediaService.analyze(url, info: info, threshold: threshold,
                                                       removeJunk: removeJunk) { p in
                Task { @MainActor [weak self] in self?.progress = p }
            }
            edited = false
            hasDetected = true  // before the cuts, so their change is written to the sidecar
            cuts = edits.cuts
            discarded = edits.discarded
            fillMissingFrames()
            selectedCut = nil
            let dropped = edits.discarded.filter { $0 }.count
            infoMessage = edits.cuts.isEmpty
                ? "장면 전환을 찾지 못했습니다. 감도를 높여 보세요."
                : (dropped > 0 ? "단색·노이즈 구간 \(dropped)개는 저장하지 않습니다. 구간 번호를 클릭하면 저장/버림이 바뀝니다." : nil)
        }
    }

    // MARK: Editing

    /// Adds a cut and returns its index, or nil when it is too close to an existing cut or an end.
    @discardableResult
    func addCut(at time: Double) -> Int? {
        guard info != nil, time > Self.minGap, time < duration - Self.minGap else { return nil }
        guard !cuts.contains(where: { abs($0 - time) < Self.minGap }) else { return nil }
        let segment = segmentIndex(at: time)
        cuts.append(time)
        cuts.sort()
        discarded.insert(discarded[segment], at: segment + 1)  // both halves keep the old flag
        fillMissingFrames()
        hasDetected = true
        edited = true
        scheduleSidecarSave()
        let index = cuts.firstIndex(of: time)
        selectedCut = index
        return index
    }

    /// Moves a cut, clamped between its neighbours so indices stay stable.
    func moveCut(_ index: Int, to time: Double) {
        guard cuts.indices.contains(index) else { return }
        let lower = (index > 0 ? cuts[index - 1] : 0) + Self.minGap
        let upper = (index < cuts.count - 1 ? cuts[index + 1] : duration) - Self.minGap
        guard lower <= upper else { return }
        edited = true
        cuts[index] = min(max(time, lower), upper)
    }

    func removeCut(_ index: Int) {
        guard cuts.indices.contains(index) else { return }
        edited = true
        cuts.remove(at: index)
        // Merged segment is discarded only if both sides were.
        discarded[index] = discarded[index] && discarded[index + 1]
        discarded.remove(at: index + 1)
        selectedCut = nil
    }

    func removeSelectedCut() {
        if let selectedCut { removeCut(selectedCut) }
    }

    /// Where to put the playhead to show the first frame after cut `i`. A cut sits on a frame's
    /// timestamp; nudging a quarter frame later keeps rounding from showing the previous frame.
    func cutDisplayTime(_ i: Int) -> Double {
        min(duration, cuts[i] + frameDuration * 0.25)
    }

    /// Moves the selected cut (or the one nearest the playhead) by whole frames and shows it.
    func nudgeCut(frames: Int) {
        guard !cuts.isEmpty else { return }
        let t = playback.currentTime
        let i = selectedCut ?? cuts.indices.min { abs(cuts[$0] - t) < abs(cuts[$1] - t) }!
        selectedCut = i
        moveCut(i, to: cuts[i] + Double(frames) * frameDuration)
        playback.pause()
        playback.seek(to: cutDisplayTime(i))
    }

    /// Index of the segment containing `time` (a cut belongs to the segment it starts). Binary search.
    func segmentIndex(at time: Double) -> Int {
        var lo = 0, hi = cuts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cuts[mid] <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// Segments overlapping t0..<t1.
    func segments(in t0: Double, _ t1: Double) -> Range<Int> {
        let first = segmentIndex(at: t0)
        let last = t1 >= duration ? cuts.count : segmentIndex(at: max(t0, t1 - 1e-9))
        return first..<(max(first, last) + 1)
    }

    func toggleDiscard(_ segment: Int) {
        guard discarded.indices.contains(segment) else { return }
        hasDetected = true
        edited = true
        discarded[segment].toggle()
    }

    func toggleDiscardAtPlayhead() {
        toggleDiscard(segmentIndex(at: playback.currentTime))
    }

    func addCutAtPlayhead() {
        addCut(at: playback.currentTime)
    }

    func jumpToCut(forward: Bool) {
        let t = playback.currentTime
        let eps = frameDuration * 0.5
        let target: Double? = forward
            ? cuts.first(where: { $0 > t + eps }) ?? duration
            : cuts.last(where: { $0 < t - eps }) ?? 0
        if let target {
            playback.pause()  // jumping to a cut is for checking it: stop there
            selectedCut = cuts.firstIndex(of: target)
            playback.seek(to: selectedCut.map(cutDisplayTime) ?? target)
        }
    }

    // MARK: Save

    func save() {
        guard let url = videoURL, let info else { return }
        let segments = zip(MediaService.segments(cuts: cuts, info: info), discarded)
            .filter { !$0.1 }.map(\.0)
        guard !segments.isEmpty else {
            errorMessage = "저장할 구간이 없습니다. 모든 구간이 버림으로 표시되어 있습니다."
            return
        }
        let outputs = MediaService.outputURLs(for: url, count: segments.count)
        let existing = outputs.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
            let alert = NSAlert()
            alert.messageText = "같은 이름의 파일이 \(existing.count)개 있습니다"
            alert.informativeText = existing.prefix(5).map(\.lastPathComponent).joined(separator: "\n")
                + (existing.count > 5 ? "\n…" : "") + "\n\n덮어쓸까요?"
            alert.addButton(withTitle: "덮어쓰기")
            alert.addButton(withTitle: "취소")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        playback.pause()
        let total = segments.reduce(0) { $0 + $1.duration }
        let folder = MediaService.outputFolder(for: url)
        runMain("저장 중") { [self] in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var done = 0.0
            for (i, segment) in segments.enumerated() {
                busy = "저장 중 (\(i + 1)/\(segments.count))"
                let base = done
                try await MediaService.exportSegment(url, info: info, segment: segment, to: outputs[i]) { t in
                    Task { @MainActor [weak self] in
                        self?.progress = total > 0 ? min(1, (base + min(t, segment.duration)) / total) : nil
                    }
                }
                done += segment.duration
            }
            lastOutputs = outputs.map { "\(folder.lastPathComponent)/\($0.lastPathComponent)" }
            flushSidecar()
            let alert = NSAlert()
            alert.messageText = "\(segments.count)개 파일을 '\(folder.lastPathComponent)' 폴더에 저장했습니다"
            alert.informativeText = outputs.map(\.lastPathComponent).prefix(8).joined(separator: "\n")
                + (outputs.count > 8 ? "\n…" : "")
            alert.addButton(withTitle: "확인")
            alert.addButton(withTitle: "Finder에서 보기")
            if alert.runModal() == .alertSecondButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting(outputs)
            }
        }
    }

    // MARK: Sidecar (<file>.videocutter.json)

    private func restoreSidecar(for url: URL, duration: Double) {
        defer { restoring = false }
        guard let saved = SidecarStore.load(for: url) else { return }
        let restored = saved.cuts.filter { $0 > 0 && $0 < duration }.sorted()
        threshold = saved.threshold
        removeJunk = saved.removeJunk
        cuts = restored
        discarded = saved.discarded.count == restored.count + 1
            ? saved.discarded : Array(repeating: false, count: restored.count + 1)
        edited = saved.edited
        lastOutputs = saved.outputs
        hasDetected = true
        if let p = saved.position, p > 0, p < duration { playback.seek(to: p) }
        infoMessage = "저장된 경계 \(restored.count)개를 불러왔습니다 (\(SidecarStore.url(for: url).lastPathComponent)). ⌘K로 다시 분석할 수 있습니다."
    }

    /// Writes the sidecar shortly after the last change (cut drags change it many times a second).
    private func scheduleSidecarSave() {
        guard !restoring, hasDetected, videoURL != nil, info != nil else { return }
        sidecarTask?.cancel()
        sidecarTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.writeSidecar()
        }
    }

    /// Writes a pending sidecar save right away (before opening another file or closing).
    func flushSidecar() {
        sidecarTask?.cancel()
        writeSidecar()
    }

    private func writeSidecar() {
        sidecarTask = nil
        guard !restoring, hasDetected, let url = videoURL, info != nil else { return }
        let sidecar = Sidecar(cuts: cuts, discarded: discarded, threshold: threshold, removeJunk: removeJunk,
                              edited: edited, position: playback.currentTime, outputs: lastOutputs)
        do {
            try SidecarStore.save(sidecar, for: url)
        } catch {
            infoMessage = "경계 정보를 저장하지 못했습니다: \(error.localizedDescription)"
        }
    }

    // MARK: Task plumbing

    func cancel() {
        mainTask?.cancel()
        mainTask = nil
        busy = nil
        progress = nil
    }

    private func runMain(_ label: String, _ work: @escaping @MainActor () async throws -> Void) {
        mainTask?.cancel()
        busy = label
        progress = nil
        mainTask = Task { [weak self] in
            do {
                try await work()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self?.errorMessage = error.localizedDescription }
            }
            if !Task.isCancelled {
                self?.busy = nil
                self?.progress = nil
            }
        }
    }

    // MARK: Thumbnails

    /// Extracts a thumbnail at the middle of every segment that has none, so each segment on the
    /// timeline shows its own picture.
    private func fillMissingFrames() {
        guard let url = videoURL, duration > 0 else { return }
        let bounds = [0.0] + cuts + [duration]
        let missing = zip(bounds, bounds.dropFirst())
            .filter { a, b in !frames.contains { $0.time >= a && $0.time <= b - frameDuration } }
            .map { ($0 + $1) / 2 }
        guard !missing.isEmpty else { return }
        for t in missing { frames.append(TimedFrame(time: t)) }
        frames.sort { $0.time < $1.time }
        let previous = frameFillTask
        frameFillTask = Task { [weak self] in
            await previous?.value  // keep extractions sequential and in order
            for t in missing {
                if Task.isCancelled { return }
                let image = try? await MediaService.frame(url, at: t, height: Self.timelineFrameHeight)
                guard let self, self.videoURL == url,
                      let i = self.frames.firstIndex(where: { $0.time == t }) else { return }
                self.frames[i].image = image
            }
        }
    }

    /// The timeline frame nearest to `time`, used as a preview before the player is ready.
    func nearestFrame(to time: Double) -> NSImage? {
        guard duration > 0, time > duration / Double(max(1, frames.count)) * 0.5 else { return thumbnail }
        return frames.image(near: time) ?? thumbnail
    }
}
