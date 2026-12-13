import AppKit
import SwiftUI

struct ContentView: View {
    @ViewState private var model = ProjectModel()
    @ViewState private var keyMonitor: Any?
    @ViewState private var wheelMonitor: Any?

    var body: some View {
        HStack(spacing: 0) {
            sidePanel
                .frame(width: 230)
            Divider()
            VStack(spacing: 0) {
                // The preview takes whatever height the (possibly multi-row) timeline leaves.
                preview
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(minHeight: 160)
                Divider()
                if model.info != nil {
                    TimelineView(model: model, zoom: model.zoom)
                        .background(FrameReporter { model.timelineFrame = $0 })
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                }
                statusBar
            }
        }
        .frame(minWidth: 980, minHeight: 640)
        .navigationTitle(model.videoURL?.lastPathComponent ?? "VideoCutter")
        .alert("오류", isPresented: Binding(get: { model.errorMessage != nil },
                                           set: { if !$0 { model.errorMessage = nil } })) {
            Button("확인") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .onAppear {
            installKeyMonitor()
            // ⌘Q does not always run onDisappear: write the pending split first.
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                   object: nil, queue: .main) { [model] _ in
                MainActor.assumeIsolated { model.flushSidecar() }
            }
            // VIDEOCUTTER_OPEN=<file> opens a file at launch. (A plain path argument would make
            // AppKit treat it as a document and skip creating the main window.)
            let env = ProcessInfo.processInfo.environment
            if let z = env["VIDEOCUTTER_ZOOM"].flatMap(Double.init) { model.setZoom(z) }  // dev
            if let path = env["VIDEOCUTTER_OPEN"] {
                model.open(URL(fileURLWithPath: path))
                if env["VIDEOCUTTER_CUT"] == "1" {  // dev: also run Cut once loading finishes
                    Task {
                        while model.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
                        model.detectCuts()
                    }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: { ["mp4", "asf"].contains($0.pathExtension.lowercased()) })
            else { return false }
            model.open(url)
            return true
        }
        .onDisappear {
            model.flushSidecar()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        }
    }

    // MARK: Preview

    @ViewBuilder
    private var preview: some View {
        ZStack {
            Color.black
            if model.playback.isReady {
                PlayerView(player: model.playback.player)
                // At 0 s AVPlayer may have no frame yet (e.g. .asf video starting at 0.046 s): show the first still.
                if model.playback.currentTime < model.frameDuration, !model.playback.isPlaying,
                   let thumbnail = model.thumbnail {
                    Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fit)
                }
            } else if let image = model.nearestFrame(to: model.playback.currentTime) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else if model.videoURL == nil {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack").font(.system(size: 48))
                    Text("Open 버튼(⌘O)으로 비디오 파일(.mp4, .asf)을 열거나 창에 끌어다 놓으세요")
                    Text("⌘K Cut: 원테이크 구간 분석 · ⌘S Save: 구간별 mp4 저장")
                        .font(.callout)
                }
                .foregroundStyle(.secondary)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if model.info != nil {
                HStack(spacing: 10) {
                    Image(systemName: model.playback.isPlaying ? "pause.fill" : "play.fill")
                    Text("\(formatTime(model.playback.currentTime)) / \(formatTime(model.duration))")
                        .monospacedDigit()
                    Text(model.segmentMode ? "구간" : "연속")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(model.segmentMode ? Color.orange : Color.gray, in: Capsule())
                    if let p = model.proxyProgress {
                        Text("재생 준비 중 \(Int(p * 100))%").foregroundStyle(.yellow)
                    }
                }
                .font(.callout)
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                .padding(10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let info = model.info {
                SegmentList(model: model, playback: model.playback, info: info)
                    .padding(10)
            }
        }
    }

    // MARK: Side panel

    private var sidePanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 8) {
                PanelButton(title: "Open", subtitle: "비디오 열기", systemImage: "folder", shortcut: "⌘O") {
                    model.chooseFile()
                }
                .keyboardShortcut("o")

                PanelButton(title: "Cut", subtitle: "원테이크 구간 분석", systemImage: "scissors", shortcut: "⌘K") {
                    model.detectCuts()
                }
                .keyboardShortcut("k")
                .disabled(model.info == nil || model.isBusy)

                PanelButton(title: "Save", subtitle: "구간별 mp4 저장", systemImage: "square.and.arrow.down",
                            shortcut: "⌘S") {
                    model.save()
                }
                .keyboardShortcut("s")
                .disabled(model.info == nil || model.isBusy || !model.hasDetected || model.keptCount == 0)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("재생 모드").font(.callout.weight(.medium))
                Picker("재생 모드", selection: Binding(get: { model.segmentMode },
                                                    set: { model.segmentMode = $0 })) {
                    Text("연속 재생").tag(false)
                    Text("구간 재생").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help("M 키로 바꿉니다. 구간 재생은 경계선에서 멈추고, Space를 누르면 다음 구간을 이어서 재생합니다.")
                Text(model.segmentMode ? "경계선에서 멈춥니다 (Space로 이어서 재생)" : "경계선을 무시하고 계속 재생합니다")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("감도").font(.callout.weight(.medium))
                // scdet threshold: lower = more cuts. Shown as sensitivity (higher = more cuts).
                Slider(value: Binding(get: { 50 - model.threshold }, set: { model.threshold = 50 - $0 }),
                       in: 10...47)
                    .help("높을수록 작은 장면 변화도 경계로 잡습니다 (임계값 \(Int(model.threshold)))")
                Toggle(isOn: $model.removeJunk) { Text("단색·노이즈 구간 버림") }
                    .toggleStyle(.checkbox)
                    .help("Cut 할 때 장면 사이의 단색 화면과 노이즈 구간을 찾아 저장 대상에서 뺍니다")
            }

            Divider()

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("도움말").font(.callout.weight(.medium))
                    ForEach(Self.helpSections, id: \.title) { section in
                        Divider().padding(.top, 6)
                        Text(section.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.top, 2)
                        ForEach(section.items, id: \.0) { key, text in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(key)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .frame(width: 78, alignment: .leading)
                                Text(text)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.background.secondary)
    }

    private static let helpSections: [(title: String, items: [(String, String)])] = [
        ("파일", [
            ("⌘O", "비디오 열기 (끌어다 놓기도 가능)"),
            ("⌘K", "구간 분석 (Cut)"),
            ("⌘S", "구간별 저장 (Save)"),
        ]),
        ("재생 · 커서", [
            ("Space", "재생 / 정지"),
            ("M", "연속 ↔ 구간 재생"),
            ("1 / 2", "연속 / 구간 재생"),
            ("드래그", "커서 이동"),
            ("← / →", "커서 1프레임 이동"),
            ("⌘ + ← / →", "커서 1초 이동"),
            ("⇧ + ← / →", "이전 / 다음 경계로"),
        ]),
        ("경계선", [
            ("클릭(선)", "경계선 선택"),
            ("⌥ + 드래그", "경계선 1프레임 단위 이동"),
            ("⌥ + ← / →", "선택한 경계선 1프레임 이동"),
            ("C", "커서 위치에 경계 추가"),
            ("더블클릭", "그 위치에 경계 추가"),
            ("Delete", "선택한 경계 삭제"),
        ]),
        ("타임라인", [
            ("⌘ + 휠", "확대 / 축소 (1× ~ 4×)"),
            ("핀치", "확대 / 축소 (트랙패드)"),
        ]),
        ("구간 저장 / 버림", [
            ("번호 클릭", "그 구간 저장 / 버림 전환"),
            ("X", "커서 구간 저장 / 버림 전환"),
        ]),
    ]

    // MARK: Status bar

    private var statusBar: some View {
        HStack(spacing: 10) {
            if let busy = model.busy {
                ProgressView().controlSize(.small)
                Text(busy)
                if let p = model.progress {
                    ProgressView(value: p).frame(width: 160)
                    Text("\(Int(p * 100))%").monospacedDigit()
                }
                Button("취소") { model.cancel() }.controlSize(.small)
            } else if let message = model.infoMessage {
                Text(message).foregroundStyle(.orange).lineLimit(1).truncationMode(.tail)
            }
            Spacer()
            if model.info != nil {
                HStack(spacing: 4) {
                    Text("타임라인 확대").foregroundStyle(.secondary)
                    Button { model.zoom(steps: -1) } label: { Image(systemName: "minus.magnifyingglass") }
                        .buttonStyle(.borderless)
                        .disabled(model.zoom <= TimelineView.zoomRange.lowerBound)
                        .help("타임라인 축소 (⇧ −)")
                    Slider(value: Binding(get: { model.zoom }, set: { model.setZoom($0) }),
                           in: TimelineView.zoomRange, step: 1)
                        .frame(width: 70)
                        .help("1×는 영상 전체를 한눈에, 4×는 구간 번호가 모두 들어갈 만큼 여러 줄로 펼칩니다. ⇧ + / ⇧ − 키나 타임라인 위 ⌘ + 마우스 휠(또는 핀치)로도 조절합니다.")
                    Text("\(Int(model.zoom))×").monospacedDigit().frame(width: 22, alignment: .leading)
                    Button { model.zoom(steps: 1) } label: { Image(systemName: "plus.magnifyingglass") }
                        .buttonStyle(.borderless)
                        .disabled(model.zoom >= TimelineView.zoomRange.upperBound)
                        .help("타임라인 확대 (⇧ +)")
                }
                .foregroundStyle(.secondary)
                Text(model.keptCount == model.segmentCount
                     ? "구간 \(model.segmentCount)개"
                     : "구간 \(model.segmentCount)개 · 저장 \(model.keptCount)개")
                    .monospacedDigit()
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 34)
    }

    // MARK: Keyboard

    /// A local monitor works regardless of which control has focus (toolbar buttons, sliders, ...).
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        let model = model
        // ⌘ + wheel or pinch over the timeline zooms it; a plain wheel scrolls the rows as usual.
        // Zoom moves in whole levels: one per wheel notch; trackpad scrolling and pinching
        // accumulate until they amount to a level.
        let gesture = ZoomAccumulator()
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { event in
            let point = event.locationInWindow
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Read only what this event type has: e.g. `magnification` on a wheel event throws,
            // and AppKit then drops the event (no scrolling at all).
            let steps: Int?
            if event.type == .magnify {
                steps = gesture.add(event.magnification, per: 0.25, phase: event.phase)
            } else if flags.contains(.command) {
                let dy = event.scrollingDeltaY
                if event.hasPreciseScrollingDeltas {
                    steps = gesture.add(dy, per: 40, phase: event.phase)
                } else {
                    steps = dy > 0 ? 1 : dy < 0 ? -1 : 0
                }
            } else {
                steps = nil
            }
            guard let steps else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard model.info != nil, model.timelineFrame.contains(point) else { return false }
                if steps != 0 { model.zoom(steps: steps) }
                return true
            }
            return handled ? nil : event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isC = event.charactersIgnoringModifiers?.lowercased() == "c"
            let handled = MainActor.assumeIsolated {
                Self.handleKey(keyCode: keyCode, flags: flags, isC: isC, model: model)
            }
            return handled ? nil : event
        }
    }

    /// Returns true when the key was consumed.
    @MainActor
    private static func handleKey(keyCode: UInt16, flags: NSEvent.ModifierFlags, isC: Bool,
                                  model: ProjectModel) -> Bool {
        if NSApp.keyWindow?.firstResponder is NSText { return false }  // typing in a text field
        if NSApp.modalWindow != nil || model.info == nil { return false }
        let mods = flags.subtracting([.numericPad, .function])  // arrow keys carry these
        let used = [NSEvent.ModifierFlags.shift, .command, .option].filter { mods.contains($0) }
        guard mods.isSubset(of: [.shift, .command, .option]), used.count <= 1 else { return false }
        let shift = mods.contains(.shift)
        if keyCode == 123 || keyCode == 124 {  // left / right
            let dir = keyCode == 123 ? -1 : 1
            if mods.contains(.option) {
                model.nudgeCut(frames: dir)
            } else if mods.contains(.command) {
                model.playback.jump(by: Double(dir))  // 1 second
            } else if shift {
                model.jumpToCut(forward: dir > 0)
            } else {
                model.playback.step(dir, frameDuration: model.frameDuration)
            }
            return true
        }
        if mods == .shift, [24, 27, 69, 78].contains(keyCode) {  // ⇧ + '+' / '-' (also keypad): timeline zoom
            model.zoom(steps: keyCode == 24 || keyCode == 69 ? 1 : -1)
            return true
        }
        guard !mods.contains(.command), !mods.contains(.option) else { return false }
        switch keyCode {
        case 49:  // space
            model.playback.togglePlay()
        case 51, 117:  // delete, forward delete
            model.removeSelectedCut()
        case 7 where !shift:  // X
            model.toggleDiscardAtPlayhead()
        case 46 where !shift:  // M
            model.segmentMode.toggle()
        case 18 where !shift:  // 1
            model.segmentMode = false
        case 19 where !shift:  // 2
            model.segmentMode = true
        default:
            guard isC, !shift else { return false }
            model.addCutAtPlayhead()
        }
        return true
    }
}

/// Large icon button for the side panel: icon, name, description and shortcut.
private struct PanelButton: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let shortcut: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(shortcut)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(Color.primary.opacity(isEnabled ? 0.07 : 0.03), in: RoundedRectangle(cornerRadius: 8))
        .opacity(isEnabled ? 1 : 0.45)
    }
}

/// Adds up small trackpad deltas (pinch or ⌘-scroll) into whole zoom steps.
private final class ZoomAccumulator: @unchecked Sendable {
    private var total: CGFloat = 0

    func add(_ delta: CGFloat, per step: CGFloat, phase: NSEvent.Phase) -> Int {
        if phase.contains(.began) { total = 0 }
        total += delta
        let steps = Int(total / step)
        total -= CGFloat(steps) * step
        if phase.contains(.ended) || phase.contains(.cancelled) { total = 0 }
        return steps
    }
}

/// Reports its frame in window coordinates whenever it moves or resizes; never takes mouse events.
private struct FrameReporter: NSViewRepresentable {
    let onChange: (CGRect) -> Void

    func makeNSView(context: Context) -> ReporterView {
        let view = ReporterView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ReporterView, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class ReporterView: NSView {
        var onChange: ((CGRect) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() { super.layout(); report() }
        override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); report() }
        override func setFrameOrigin(_ newOrigin: NSPoint) { super.setFrameOrigin(newOrigin); report() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); report() }
        func report() {
            guard window != nil else { return }
            onChange?(convert(bounds, to: nil))
        }
    }
}

/// Bottom-right over the video: every segment with its length and the most its saved file can
/// take, the one under the playhead highlighted and kept in view. Click a row to go there.
private struct SegmentList: View {
    let model: ProjectModel
    let playback: PlaybackController
    let info: VideoInfo

    var body: some View {
        // Only the current index changes while playing; the rows below redraw just when it does.
        let current = model.segmentIndex(at: playback.currentTime)
        GeometryReader { geo in
            SegmentRows(bounds: model.bounds, labels: model.fileLabels, info: info, current: current,
                        maxHeight: min(12 * 20, max(60, geo.size.height - 40))) { i in  // up to 12 rows, then scroll
                playback.pause()
                playback.seek(to: i == 0 ? 0 : model.cutDisplayTime(i - 1))
            }
            .equatable()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        .frame(width: 250)
    }
}

private struct SegmentRows: View, Equatable {
    let bounds: [Double]
    let labels: [String?]
    let info: VideoInfo
    let current: Int
    let maxHeight: CGFloat
    let select: (Int) -> Void

    static func == (a: SegmentRows, b: SegmentRows) -> Bool {
        a.current == b.current && a.maxHeight == b.maxHeight && a.bounds == b.bounds && a.labels == b.labels
            && a.info.duration == b.info.duration
    }

    private static let rowHeight: CGFloat = 20

    private func size(_ length: Double) -> String {
        MediaService.maxExportSize(info, duration: length)
            .map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
    }

    var body: some View {
        let count = max(0, bounds.count - 1)
        let lengths = (0..<count).map { bounds[$0 + 1] - bounds[$0] }
        let kept = (0..<count).filter { labels.indices.contains($0) && labels[$0] != nil }
        let keptLength = kept.reduce(0) { $0 + lengths[$1] }
        VStack(alignment: .leading, spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<count, id: \.self) { i in
                            row(i, length: lengths[i]).id(i)
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .frame(height: min(CGFloat(count) * Self.rowHeight, maxHeight))
                .onChange(of: current) { _, c in
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(c, anchor: .center) }
                }
                .onAppear { proxy.scrollTo(current, anchor: .center) }
            }
            Divider().overlay(Color.white.opacity(0.3))
            HStack(spacing: 6) {
                Text("저장 \(kept.count)개").frame(width: 66, alignment: .leading)
                Text(formatTime(keptLength)).monospacedDigit()
                Spacer(minLength: 4)
                Text("최대 약 \(size(keptLength))").monospacedDigit()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)
        }
        .foregroundStyle(.white)
        .padding(6)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }

    private func row(_ i: Int, length: Double) -> some View {
        let label = labels.indices.contains(i) ? labels[i] : nil
        let isCurrent = i == current
        return Button { select(i) } label: {
            HStack(spacing: 6) {
                Text(label ?? "버림")
                    .strikethrough(label == nil)
                    .foregroundStyle(label == nil ? Color.white.opacity(0.5) : Color.white)
                    .frame(width: 66, alignment: .leading)
                Text(formatTime(length)).monospacedDigit()
                Spacer(minLength: 4)
                Text(label == nil ? "저장 안 함" : size(length))
                    .monospacedDigit()
                    .foregroundStyle(label == nil ? Color.white.opacity(0.5) : Color.white)
            }
            .font(.caption.weight(isCurrent ? .bold : .regular))
            .padding(.horizontal, 6)
            .frame(height: Self.rowHeight)
            .background(isCurrent ? Color.accentColor.opacity(0.85) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
