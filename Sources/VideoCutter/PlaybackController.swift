import AVFoundation
import Observation

/// Owns the AVPlayer and exposes the playhead position. `currentTime` is meaningful even before
/// a playable item exists, so the timeline crosshair can be moved while the proxy is being built.
///
/// In segment mode, playback pauses by itself at the next cut line (on the first frame of the next
/// take); Space plays on from there. Continuous mode ignores the cut lines.
@Observable
@MainActor
final class PlaybackController {
    let player = AVPlayer()
    private(set) var isReady = false
    private(set) var isPlaying = false
    var currentTime: Double = 0
    var duration: Double = 0
    /// True for a moment after the playhead is moved by the user (seek or step), to show its time.
    private(set) var isMoving = false

    /// Segment mode: pause at the next stop. Continuous mode (false): play through.
    var segmentMode = false { didSet { armStop() } }
    /// Where segment-mode playback pauses (sorted), kept in step by the model.
    @ObservationIgnored var stops: [Double] = [] {
        didSet { if stops != oldValue { armStop() } }
    }

    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var boundaryObserver: Any?
    /// The stop segment mode is waiting for, while playing.
    @ObservationIgnored private var stopAt: Double?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var movingTask: Task<Void, Never>?

    private func markMoving() {
        isMoving = true
        movingTask?.cancel()
        movingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.isMoving = false
        }
    }

    init() {
        player.actionAtItemEnd = .pause
        let interval = CMTime(value: 1, timescale: 30)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isReady, !self.isSeeking, self.pendingSeek == nil else { return }
                if self.player.rate != 0 { self.currentTime = time.seconds }
                self.isPlaying = self.player.rate != 0
                // Backstop in case the boundary observer did not fire.
                if let stop = self.stopAt, self.isPlaying, time.seconds >= stop + 0.05 { self.reachedStop() }
            }
        }
    }

    func load(_ url: URL) {
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPlaying = false
                self.clearStop()
                self.currentTime = self.duration
            }
        }
        isReady = true
        seek(to: currentTime)
    }

    func unload() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        clearStop()
        isReady = false
        isPlaying = false
        currentTime = 0
        duration = 0
        pendingSeek = nil
    }

    func togglePlay() {
        guard isReady else { return }
        if isPlaying {
            pause()
        } else {
            if currentTime >= duration - 0.05 { seek(to: 0) }
            player.play()
            isPlaying = true
            armStop()
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
        currentTime = player.currentTime().seconds.isFinite ? player.currentTime().seconds : currentTime
        clearStop()
    }

    /// Exact (zero-tolerance) seek. Rapid calls while scrubbing are coalesced so only the latest target is chased.
    func seek(to time: Double) {
        let t = min(max(0, time), max(0, duration))
        currentTime = t
        markMoving()
        clearStop()  // re-armed from the new position once the seek lands
        guard isReady else { return }
        if isSeeking {
            pendingSeek = t
            return
        }
        isSeeking = true
        player.seek(to: CMTime(seconds: t, preferredTimescale: 90_000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSeeking = false
                if let next = self.pendingSeek {
                    self.pendingSeek = nil
                    self.seek(to: next)
                } else {
                    self.armStop()
                }
            }
        }
    }

    /// Moves the playhead by a time offset; playback (if running) continues from there.
    func jump(by seconds: Double) {
        let now = isPlaying ? player.currentTime().seconds : currentTime
        seek(to: (now.isFinite ? now : currentTime) + seconds)
    }

    /// Moves the playhead by whole frames. While playing, playback continues from the new spot;
    /// when paused, AVPlayer steps exactly by decoded frames.
    func step(_ frames: Int, frameDuration: Double) {
        if isPlaying {
            let now = player.currentTime().seconds
            seek(to: (now.isFinite ? now : currentTime) + Double(frames) * frameDuration)
            return
        }
        markMoving()
        guard isReady, let item = player.currentItem, !isSeeking else {
            seek(to: currentTime + Double(frames) * frameDuration)
            return
        }
        item.step(byCount: frames)
        let t = player.currentTime().seconds
        // step(byCount:) updates currentTime asynchronously; estimate now, refine shortly after.
        currentTime = min(max(0, t + Double(frames) * frameDuration), duration)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard let self, !self.isPlaying, !self.isSeeking else { return }
            let actual = self.player.currentTime().seconds
            if actual.isFinite { self.currentTime = actual }
        }
    }

    // MARK: Segment mode

    /// Sets up the pause at the first stop after the playhead (only while playing in segment mode).
    private func armStop() {
        clearStop()
        guard segmentMode, isPlaying, !isSeeking, pendingSeek == nil else { return }
        let now = player.currentTime().seconds.isFinite ? player.currentTime().seconds : currentTime
        // A stop at (or just behind) the playhead is where playback resumed from, not the next one.
        guard let next = stops.first(where: { $0 > now + 0.02 }) else { return }
        stopAt = next
        boundaryObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: CMTime(seconds: next, preferredTimescale: 90_000))], queue: .main
        ) { [weak self] in
            MainActor.assumeIsolated { self?.reachedStop() }
        }
    }

    private func clearStop() {
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        stopAt = nil
    }

    /// Pauses exactly on the stop (the first frame of the next take).
    private func reachedStop() {
        guard segmentMode, isPlaying, let stop = stopAt else { return }
        player.pause()
        isPlaying = false
        seek(to: stop)
    }
}
