import AppKit
import SwiftUI

/// Multi-row timeline. The whole video is laid out over as many rows as needed so that even the
/// shortest segment has room for its label; each row covers an equal slice of time.
///
/// Mouse: drag = move the playhead (crosshair); ⌥-drag on a cut line = move it in whole frames;
/// click the label band = toggle save/discard of that segment; double-click = add a cut.
struct TimelineView: View {
    let model: ProjectModel
    let zoom: Double

    @ViewState private var width: CGFloat = 0
    @ViewState private var drag: DragMode?
    /// Pointer position, kept outside this view's state so moving the mouse (or scrolling the
    /// rows under it) redraws only the hover line, not every row.
    @ViewState private var hover = HoverPoint()

    private enum DragMode {
        case scrub
        case cut(index: Int, origin: Double)
        case ruler(startTime: Double)
    }

    /// Row geometry derived once per render.
    private struct Layout {
        var rows: Int
        var visible: Int
        var rowDuration: Double
        var rowWidth: CGFloat      // width of a row (less the scrollbar when scrolling)
        var scrolls: Bool { rows > visible }
    }

    static let rulerHeight: CGFloat = 22
    static let stripHeight: CGFloat = 60
    static let rowSpacing: CGFloat = 6
    static var rowHeight: CGFloat { rulerHeight + stripHeight }
    /// Space a segment needs so its label fits comfortably.
    static let minSegmentWidth: CGFloat = 44
    static let maxVisibleRows = 5
    static let maxRows = 1000  // rows are lazy, so only those on screen cost anything
    static let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    private let hitSlop: CGFloat = 6

    private var duration: Double { max(model.duration, 0.001) }

    static let zoomRange = 1.0...4.0

    /// Zoom levels 1–4:
    /// - 1× is an overview: the whole video in the rows on screen (no scrolling).
    /// - 4× gives typical short segments room for their number (at least 4× the overview).
    /// - Levels in between grow geometrically.
    private var layout: Layout {
        var rows = 1
        if width > 0 {
            let fit = max(width, Self.minSegmentWidth * CGFloat(duration / model.shortSegment)) / width
            let overview = min(Double(Self.maxVisibleRows), max(1, Double(fit).rounded(.up)))
            let detailed = max(overview * 4, Double(fit))
            let z = min(max(zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
            let target = overview * pow(detailed / overview, (z - 1) / 3)
            rows = min(max(Int(target.rounded()), 1), Self.maxRows)
        }
        let visible = min(rows, Self.maxVisibleRows)
        let rowWidth = max(1, rows > visible ? width - Self.scrollerWidth : width)
        return Layout(rows: rows, visible: visible, rowDuration: duration / Double(rows), rowWidth: rowWidth)
    }

    var body: some View {
        let layout = layout
        // Lazy, so only the rows on screen are rebuilt when thumbnails arrive or the playhead moves.
        let content = LazyVStack(spacing: Self.rowSpacing) {
            ForEach(0..<layout.rows, id: \.self) { r in
                TimelineRow(model: model, t0: Double(r) * layout.rowDuration,
                            t1: Double(r + 1) * layout.rowDuration, width: layout.rowWidth,
                            isLast: r == layout.rows - 1)
                    .equatable()
                    .frame(width: layout.rowWidth, height: Self.rowHeight)
                    .id(r)
            }
        }
        .frame(width: layout.rowWidth, alignment: .leading)
        .overlay(alignment: .topLeading) {
            HoverIndicator(hover: hover, active: drag == nil) { hoverMark($0, layout) }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let p): hover.point = p
            case .ended: hover.point = nil
            }
        }
        .gesture(dragGesture(layout))
        .simultaneousGesture(
            SpatialTapGesture(count: 2).onEnded { value in
                let hit = locate(value.location, layout)
                guard !hit.inRuler else { return }
                if model.addCut(at: hit.time) != nil { model.playback.seek(to: hit.time) }
            }
        )
        let height = CGFloat(layout.visible) * Self.rowHeight + CGFloat(layout.visible - 1) * Self.rowSpacing
        // Measure the space offered on an empty view and draw the rows on top of it, so the rows'
        // own size can never feed back into the measured width.
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
            .overlay(alignment: .topLeading) {
                Group {
                    if layout.scrolls {
                        ScrollViewReader { proxy in
                            ScrollView(.vertical) {
                                content.background(AlwaysShowScroller())
                            }
                            .background(
                                RowFollower(model: model, playback: model.playback, rowDuration: layout.rowDuration,
                                            rows: layout.rows, visibleRows: layout.visible,
                                            enabled: drag == nil, proxy: proxy)
                            )
                        }
                    } else {
                        content
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
                .clipped()
            }
    }

    // MARK: Hover

    /// A faint line and time badge under the mouse pointer.
    private func hoverMark(_ p: CGPoint, _ layout: Layout) -> some View {
        let hit = locate(p, layout)
        let top = CGFloat(hit.row) * (Self.rowHeight + Self.rowSpacing)
        return ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.white.opacity(0.55))
                    .frame(width: 1, height: Self.rowHeight)
                    .offset(x: hit.xInRow, y: top)
                TimeBadge(time: hit.time, color: Color(white: 0.15), textColor: .white)
                    .offset(x: badgeX(hit.xInRow, layout), y: top + 2)
        }
        .allowsHitTesting(false)
    }

    private func badgeX(_ x: CGFloat, _ layout: Layout) -> CGFloat {
        let badgeWidth: CGFloat = 70
        return x + 6 + badgeWidth > layout.rowWidth ? x - 6 - badgeWidth : x + 6
    }

    // MARK: Hit testing

    private func locate(_ p: CGPoint, _ layout: Layout)
        -> (row: Int, time: Double, xInRow: CGFloat, inRuler: Bool) {
        let pitch = Self.rowHeight + Self.rowSpacing
        let row = min(max(Int(p.y / pitch), 0), layout.rows - 1)
        let x = min(max(p.x, 0), layout.rowWidth)
        let t = (Double(row) + Double(x / layout.rowWidth)) * layout.rowDuration
        return (row, min(t, duration), x, p.y - CGFloat(row) * pitch < Self.rulerHeight)
    }

    /// The cut line under the pointer (same row, within a few points), if any.
    private func cutNear(_ p: CGPoint, _ layout: Layout) -> Int? {
        let hit = locate(p, layout)
        // Only the cuts within the hit slop of the pointer (binary search, not a scan of all cuts).
        let slop = Double(hitSlop / layout.rowWidth) * layout.rowDuration
        let t0 = Double(hit.row) * layout.rowDuration
        let cuts = model.cuts
        let first = model.segmentIndex(at: hit.time - slop - 1e-9)
        let last = min(cuts.count, model.segmentIndex(at: hit.time + slop))
        guard first < last else { return nil }
        return (first..<last)
            .filter { cuts[$0] >= t0 && cuts[$0] <= t0 + layout.rowDuration }
            .map { ($0, abs(CGFloat((cuts[$0] - t0) / layout.rowDuration) * layout.rowWidth - hit.xInRow)) }
            .filter { $0.1 <= hitSlop }
            .min { $0.1 < $1.1 }?.0
    }

    // MARK: Gestures

    private func dragGesture(_ layout: Layout) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let hit = locate(value.location, layout)
                if drag == nil {
                    let start = locate(value.startLocation, layout)
                    let nearCut = cutNear(value.startLocation, layout)
                    model.playback.pause()
                    if NSEvent.modifierFlags.contains(.option), let c = nearCut {
                        drag = .cut(index: c, origin: model.cuts[c])
                        model.selectedCut = c
                    } else if start.inRuler {
                        drag = .ruler(startTime: start.time)
                    } else {
                        drag = .scrub
                        model.selectedCut = nearCut  // clicking a line selects it (for ⌥←/→, Delete)
                        model.playback.seek(to: hit.time)
                    }
                    return
                }
                switch drag {
                case .cut(let i, let origin):
                    // Move in whole frames relative to where the line started.
                    let frames = ((hit.time - origin) / model.frameDuration).rounded()
                    model.moveCut(i, to: origin + frames * model.frameDuration)
                    model.playback.seek(to: model.cutDisplayTime(i))
                case .ruler:
                    if abs(value.translation.width) > 3 || abs(value.translation.height) > 3 {
                        drag = .scrub
                        model.playback.seek(to: hit.time)
                    }
                case .scrub:
                    model.playback.seek(to: hit.time)
                case nil:
                    break
                }
            }
            .onEnded { _ in
                if case .ruler(let t) = drag {
                    model.toggleDiscard(model.segmentIndex(at: t))
                }
                drag = nil
            }
    }
}

/// Forces the enclosing NSScrollView to show a permanent (legacy-style) vertical scrollbar instead
/// of the overlay scroller that only appears while scrolling.
private struct AlwaysShowScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ConfiguringView() }

    func updateNSView(_ view: NSView, context: Context) {}

    /// Configures the scroll view once it is inside one (not on every SwiftUI update).
    private final class ConfiguringView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let scrollView = enclosingScrollView else { return }
            scrollView.scrollerStyle = .legacy
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = false
        }
    }
}

@Observable
final class HoverPoint {
    var point: CGPoint?
}

/// Draws the hover mark; the only view that reads the pointer position.
private struct HoverIndicator<Mark: View>: View {
    let hover: HoverPoint
    let active: Bool
    let mark: (CGPoint) -> Mark

    var body: some View {
        if active, let p = hover.point { mark(p) }
    }
}

/// Small rounded time label used for the hover position and the moving playhead.
struct TimeBadge: View {
    let time: Double
    var color: Color = .yellow
    var textColor: Color = .black

    var body: some View {
        Text(formatTime(time))
            .font(.caption2.monospacedDigit().weight(.semibold))
            .foregroundStyle(textColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color, in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
    }
}

/// mm:ss.ff (hundredths), or h:mm:ss.ff past an hour.
func formatTime(_ t: Double) -> String {
    let total = max(0, t)
    let h = Int(total) / 3600
    let m = Int(total) / 60 % 60
    let s = Int(total) % 60
    let cs = min(99, Int(((total - floor(total)) * 100).rounded(.down)))
    return h > 0 ? String(format: "%d:%02d:%02d.%02d", h, m, s, cs)
                 : String(format: "%02d:%02d.%02d", m, s, cs)
}

// MARK: - Row

private struct TimelineRow: View, Equatable {
    let model: ProjectModel
    let t0: Double
    let t1: Double
    let width: CGFloat
    let isLast: Bool

    static func == (a: TimelineRow, b: TimelineRow) -> Bool {
        a.model === b.model && a.t0 == b.t0 && a.t1 == b.t1 && a.width == b.width && a.isLast == b.isLast
    }

    private func x(_ t: Double) -> CGFloat { CGFloat((t - t0) / (t1 - t0)) * width }

    var body: some View {
        // Only this row's segments (binary search over the cached bounds), never the whole file.
        let bounds = model.bounds
        let range = model.segments(in: t0, t1).clamped(to: 0..<(bounds.count - 1))
        let cuts = model.cuts
        // Cut i is the start of segment i + 1.
        let cutRange = max(0, range.lowerBound - 1)..<min(cuts.count, range.upperBound)
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                labels(bounds: bounds, range: range)
                FilmStrip(frames: model.frames, aspect: model.info?.aspect ?? 4.0 / 3.0,
                          bounds: Array(bounds[range.lowerBound...range.upperBound]),
                          frameDuration: model.frameDuration, t0: t0, t1: t1)
                    .equatable()
                    .frame(width: width, height: TimelineView.stripHeight)
                    .overlay(alignment: .topLeading) { discardOverlay(bounds: bounds, range: range) }
            }

            ForEach(cutRange, id: \.self) { i in
                let t = cuts[i]
                if t >= t0 && t <= t1 {
                    let selected = model.selectedCut == i
                    Rectangle()
                        .fill(selected ? Color.orange : Color.red)
                        .frame(width: selected ? 3 : 2, height: TimelineView.rowHeight)
                        .offset(x: x(t) - (selected ? 1.5 : 1))
                }
            }

            Playhead(playback: model.playback, t0: t0, t1: t1, width: width, isLast: isLast)
        }
        .frame(width: width, height: TimelineView.rowHeight, alignment: .topLeading)
        .clipped()
        .allowsHitTesting(false)
    }

    /// Segment labels: file number for kept segments, "버림" for discarded ones.
    private func labels(bounds: [Double], range: Range<Int>) -> some View {
        let numbers = model.fileLabels
        return ZStack(alignment: .topLeading) {
            Color(nsColor: .windowBackgroundColor)
            ForEach(range, id: \.self) { i in
                let a = max(bounds[i], t0), b = min(bounds[i + 1], t1)
                if b > a {
                    let x0 = x(a), x1 = x(b)
                    let label = i < numbers.count ? numbers[i] : nil
                    Text(label ?? "버림")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .strikethrough(label == nil)
                        .foregroundStyle(label == nil ? Color.secondary : Color.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(label == nil ? Color.clear : Color.accentColor.opacity(0.3),
                                    in: Capsule())
                        .fixedSize()
                        .frame(width: max(0, x1 - x0), height: TimelineView.rulerHeight)
                        .offset(x: x0)
                        .opacity(x1 - x0 > 26 ? 1 : 0)
                }
            }
        }
        .frame(height: TimelineView.rulerHeight)
        .clipped()
    }

    private func discardOverlay(bounds: [Double], range: Range<Int>) -> some View {
        let discarded = model.discarded
        return ZStack(alignment: .topLeading) {
            ForEach(range.clamped(to: 0..<discarded.count), id: \.self) { i in
                let a = max(bounds[i], t0), b = min(bounds[i + 1], t1)
                if discarded[i], b > a {
                    ZStack {
                        Color.black.opacity(0.7)
                        // Shrinks with the segment but never below 8pt, so narrow segments still show it.
                        let side = max(8, min(18, x(b) - x(a) - 4))
                        XMark()
                            .stroke(.white.opacity(0.75), style: StrokeStyle(lineWidth: side < 12 ? 2 : 3, lineCap: .round))
                            .frame(width: side, height: side)
                    }
                    .frame(width: max(0, x(b) - x(a)), height: TimelineView.stripHeight)
                    .offset(x: x(a))
                }
            }
        }
        .frame(width: width, height: TimelineView.stripHeight, alignment: .topLeading)
    }
}

/// Thumbnails for one row's time slice, laid out per segment so cells never straddle a cut line;
/// every cell shows a frame from inside its own segment. Equatable so playhead updates skip it.
private struct FilmStrip: View, Equatable {
    let frames: [TimedFrame]
    let aspect: Double
    let bounds: [Double]   // bounds of the segments overlapping this row (first start … last end)
    let frameDuration: Double
    let t0: Double
    let t1: Double

    static func == (a: FilmStrip, b: FilmStrip) -> Bool {
        a.aspect == b.aspect && a.t0 == b.t0 && a.t1 == b.t1 && a.bounds == b.bounds
            && a.frames.count == b.frames.count
            && zip(a.frames, b.frames).allSatisfy { $0.time == $1.time && $0.image === $1.image }
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let natural = geo.size.height * aspect
            let x: (Double) -> CGFloat = { CGFloat(($0 - t0) / (t1 - t0)) * width }
            ZStack(alignment: .topLeading) {
                ForEach(0..<max(0, bounds.count - 1), id: \.self) { s in
                    let a = max(bounds[s], t0), b = min(bounds[s + 1], t1)
                    if b > a {
                        let w = x(b) - x(a)
                        let cells = max(1, Int((w / natural).rounded()))
                        let cellWidth = w / CGFloat(cells)
                        // A sample taken at t shows the first frame at or after t, so one taken
                        // within a frame of the next cut may already show the next take.
                        let segment = bounds[s]...max(bounds[s], bounds[s + 1] - frameDuration)
                        HStack(spacing: 0) {
                            ForEach(0..<cells, id: \.self) { c in
                                let t = a + (Double(c) + 0.5) / Double(cells) * (b - a)
                                Group {
                                    if let image = frames.image(near: t, within: segment) {
                                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                                    } else {
                                        Color.gray.opacity(0.25)
                                    }
                                }
                                .frame(width: cellWidth, height: geo.size.height)
                                .clipped()
                                .overlay(alignment: .trailing) {
                                    Rectangle().fill(.black.opacity(0.5)).frame(width: 1)
                                }
                            }
                        }
                        .frame(width: w, height: geo.size.height)
                        .offset(x: x(a))
                    }
                }
            }
        }
        .background(Color.black)
    }
}

/// The playback crosshair: a yellow line with a triangular handle, drawn in the row it falls in.
/// While the playhead is being moved (drag, keys) it also shows the current time.
private struct Playhead: View {
    let playback: PlaybackController
    let t0: Double
    let t1: Double
    let width: CGFloat
    let isLast: Bool

    var body: some View {
        let t = playback.currentTime
        if t >= t0 && (t < t1 || (isLast && t <= t1 + 0.001)) {
            let x = CGFloat((t - t0) / (t1 - t0)) * width
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .top) {
                    Rectangle()
                        .fill(Color.yellow)
                        .frame(width: 1.5, height: TimelineView.rowHeight)
                    Triangle()
                        .fill(Color.yellow)
                        .frame(width: 12, height: 9)
                }
                .frame(width: 12)
                .offset(x: x - 6)
                if playback.isMoving {
                    TimeBadge(time: t)
                        .offset(x: x + 76 > width ? x - 76 : x + 8, y: TimelineView.rulerHeight + 2)
                }
            }
        }
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}

/// Keeps the playhead's row on the middle line of the timeline when it has more rows than fit,
/// scrolling there with a short animation.
/// - Paused: whenever the playhead moves to another row (click, keys, jumps), that row is centred.
/// - Playing: when a new segment starts, the row it starts in is centred. Inside a segment that spans
///   several rows nothing moves, so the view does not jump at every row; only if the playhead
///   leaves the rows on screen is its row centred.
/// The first and last rows stop at the top and bottom edges.
private struct RowFollower: View {
    let model: ProjectModel
    let playback: PlaybackController
    let rowDuration: Double
    let rows: Int
    let visibleRows: Int
    let enabled: Bool
    let proxy: ScrollViewProxy

    /// The row last put in the middle (an estimate of what is on screen).
    @ViewState private var centered = 0

    private func row(at t: Double) -> Int { min(rows - 1, max(0, Int(t / max(rowDuration, 0.001)))) }

    private func center(_ r: Int, animated: Bool) {
        // Where the view actually ends up: the first and last rows stop at the edges.
        let half = visibleRows / 2
        centered = min(max(r, half), max(half, rows - 1 - (visibleRows - 1 - half)))
        if animated {
            withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(r, anchor: .center) }
        } else {
            proxy.scrollTo(r, anchor: .center)
        }
    }

    private func isOnScreen(_ r: Int) -> Bool {
        let half = visibleRows / 2
        return r >= centered - half && r <= centered + (visibleRows - 1 - half)
    }

    var body: some View {
        let t = playback.currentTime
        let row = row(at: t)
        let segment = model.segmentIndex(at: t)
        Color.clear
            .onChange(of: segment) { _, s in
                guard enabled, playback.isPlaying else { return }
                let start = model.bounds.indices.contains(s) ? model.bounds[s] : t
                center(self.row(at: start), animated: true)
            }
            .onChange(of: row) { _, r in
                guard enabled else { return }
                if !playback.isPlaying || !isOnScreen(r) { center(r, animated: true) }
            }
            .onChange(of: enabled) { _, on in
                if on, !playback.isPlaying { center(row, animated: true) }  // drag ended
            }
            .onChange(of: rows) { center(row, animated: false) }  // zoom changed
            .onAppear { center(row, animated: false) }
    }
}

/// An "×" that scales with its frame (the SF Symbol has a fixed minimum look).
struct XMark: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.move(to: CGPoint(x: r.maxX, y: r.minY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        return p
    }
}
