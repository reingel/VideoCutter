import AVFoundation
import Observation

/// Owns the AVPlayer and exposes the playhead position. `currentTime` is meaningful even before
/// a playable item exists, so the timeline crosshair can be moved while the proxy is being built.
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

    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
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
                self?.isPlaying = false
                if let self { self.currentTime = self.duration }
            }
        }
        isReady = true
        seek(to: currentTime)
    }

    func unload() {
        player.pause()
        player.replaceCurrentItem(with: nil)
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
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
        currentTime = player.currentTime().seconds.isFinite ? player.currentTime().seconds : currentTime
    }

    /// Exact (zero-tolerance) seek. Rapid calls while scrubbing are coalesced so only the latest target is chased.
    func seek(to time: Double) {
        let t = min(max(0, time), max(0, duration))
        currentTime = t
        markMoving()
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
}
