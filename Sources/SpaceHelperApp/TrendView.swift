import SwiftUI
import SpaceHelperCore

enum TimelineSelection: Hashable {
    case range(ClosedRange<Date>)
    case point(Date)
}

struct TimelineDirectoryNavigation {
    private(set) var path: String?
    private(set) var back: [String] = []
    private(set) var forward: [String] = []

    mutating func open(_ next: String, root: String) {
        let previous = path ?? root
        guard next != previous else { return }
        back.append(previous)
        forward.removeAll()
        path = next
    }

    mutating func goBack(root: String) {
        guard let previous = back.popLast() else { return }
        forward.append(path ?? root)
        path = previous
    }

    mutating func goForward(root: String) {
        guard let next = forward.popLast() else { return }
        back.append(path ?? root)
        path = next
    }
}

struct TrendView<Summary: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let plotHeight: CGFloat
    let initialMB: Binding<Int>?
    @Binding var inspection: TimelineSelection?
    var presentedInspection: TimelineSelection?
    var historicalDirectory: String? = nil
    var historicalTrend: ActivityTrendHistory?
    @ViewBuilder var summary: () -> Summary
    @State private var viewport = TrendViewport()
    @State private var history: ActivityTrendHistory?
    @State private var selectingRange = false
    @State private var brush: Brush?
    @GestureState private var draggingRange = false

    private struct Brush {
        let domain: ClosedRange<Date>
        var range: ClosedRange<Date>
    }

    private var hasSelectedRange: Bool {
        if case .range = inspection { return true }
        return false
    }

    var body: some View {
        let now = model.changeReferenceDate ?? Date()
        let current = model.directoryTrend
        let browsing = viewport.historical != nil
        let requested = presentedInspection == nil ? nil : historicalDirectory
        let snapshot = requested != nil ? historicalTrend : browsing ? history : nil
        let earliest = snapshot?.earliest ?? model.trendHistoryStart(now: now) ?? now
        let end = snapshot?.through ?? current?.through ?? now
        let start = current?.from ?? max(earliest, end - (model.changeInterval.seconds ?? 3600))
        let live = min(start, end - 1)...end
        let window = viewport.window(live: live, earliest: earliest)
        let displayWindow = window ?? (requested == nil ? nil : live)
        let visible = displayWindow.flatMap { range in
            snapshot?.window(range) ?? (requested == nil ? current?.preview(in: range) : nil)
        }
        let trend = requested == nil ? visible?.trend ?? current : visible?.trend
        let range = visible?.scale ?? trend?.points.reduce(0.0...0.0) { range, point in
            let value = Double(point.netBytes)
            return min(range.lowerBound, value)...max(range.upperBound, value)
        }
        TrendChartFrame(viewport: $viewport, live: live, earliest: earliest, height: plotHeight,
                        values: range ?? 0...0, kind: .folder, initialMB: initialMB,
                        allowsDragPan: !selectingRange, rangeMode: trend == nil ? nil : $selectingRange,
                        hasSelectedRange: hasSelectedRange,
                        clearInspection: (inspection != nil || selectingRange) ? returnToLive : nil,
                        summary: summary) { axis in
            chart(trend, scale: range, axis: axis)
                .accessibilityIdentifier("file-activity-trend")
        }
        .task(id: browsing) {
            guard browsing else {
                history = nil
                return
            }
            let result = await model.chartHistory(now: now)
            if !Task.isCancelled { history = result }
        }
    }

    private func returnToLive() {
        brush = nil
        selectingRange = false
        inspection = nil
    }

    @ViewBuilder private func chart(_ trend: ActivityTrend?, scale: ClosedRange<Double>?, axis: TrendAxis?) -> some View {
        if let trend, let scale {
            VStack(spacing: zoom.points(2)) {
                GeometryReader { geometry in
                    plot(trend.sampled(width: geometry.size.width), scale: scale, axis: axis, size: geometry.size)
                        .background(TrendAxisGrid(axis: axis).equatable())
                }
                TrendTimeAxis(start: time(trend.from, in: trend), end: time(trend.through, in: trend),
                              detail: nil)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(trend.points.last.map {
                language.text("净变化趋势，\(trend.points.count) 条变化，\(time($0.date, in: trend))，\(language.signedBytes($0.deltaBytes))")
            } ?? language.text(trend.gaps.isEmpty ? "此时段暂无净变化" : "区间含监控中断"))
        } else {
            Text(language.text("此时段暂无净变化"))
                .font(zoom.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func plot(_ trend: ActivityTrend, scale: ClosedRange<Double>, axis: TrendAxis?, size: CGSize) -> some View {
        let inset = zoom.points(TrendTimeAxis.plotInset)
        let vertical = axis == nil ? inset : zoom.points(TrendAxis.verticalInset)
        let plotWidth = max(0, size.width - 2 * inset)
        let plotHeight = max(0, size.height - 2 * vertical)
        let duration = max(1, trend.through.timeIntervalSince(trend.from))
        let minimum = axis?.lower ?? scale.lowerBound
        let maximum = axis?.upper ?? scale.upperBound
        let span = max(1, maximum - minimum)
        func x(_ date: Date) -> CGFloat {
            inset + plotWidth * min(1, max(0, date.timeIntervalSince(trend.from) / duration))
        }
        func y(_ value: Int64) -> CGFloat {
            vertical + plotHeight * (maximum - Double(value)) / span
        }
        func date(at position: CGFloat, in domain: ClosedRange<Date>) -> Date {
            let fraction = min(1, max(0, (position - inset) / max(1, plotWidth)))
            return domain.lowerBound + Double(fraction) * domain.upperBound.timeIntervalSince(domain.lowerBound)
        }
        func stepCurve() -> [CGPoint] {
            var previousY = y(0)
            var line = [CGPoint(x: inset, y: previousY)]
            line.reserveCapacity(2 * trend.points.count + 2)
            for sample in trend.points {
                let stepX = x(sample.date)
                line.append(CGPoint(x: stepX, y: previousY))
                previousY = y(sample.netBytes)
                line.append(CGPoint(x: stepX, y: previousY))
            }
            line.append(CGPoint(x: inset + plotWidth, y: previousY))
            return line
        }
        func select(_ position: CGFloat?) -> ActivityTrendPoint? {
            let points = trend.points
            guard let position, points.count > 1 else { return points.count == 1 ? points.first : nil }
            var low = 0, high = points.count
            while low < high {
                let mid = (low + high) / 2
                if x(points[mid].date) < position { low = mid + 1 } else { high = mid }
            }
            if low == 0 { return points.first }
            if low == points.count { return points.last }
            return position - x(points[low - 1].date) <= x(points[low].date) - position ? points[low - 1] : points[low]
        }
        let domain = trend.from...trend.through
        let content = ZStack(alignment: .topLeading) {
            ForEach(trend.gaps.indices, id: \.self) { index in
                let gap = trend.gaps[index]
                Rectangle().fill(.secondary.opacity(0.12))
                    .frame(width: x(gap.upperBound) - x(gap.lowerBound), height: size.height)
                    .offset(x: x(gap.lowerBound))
            }
            if axis == nil {
                Path { path in
                    path.move(to: CGPoint(x: inset, y: y(0)))
                    path.addLine(to: CGPoint(x: inset + plotWidth, y: y(0)))
                }
                .stroke(.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            Canvas { context, _ in
                let paths = Self.stepPaths(trend.points, from: inset, through: inset + plotWidth, x: x, y: y)
                for sign in [Int64(0), -1, 1] {
                    guard let path = paths[sign] else { continue }
                    context.stroke(path, with: .color(MetricView.changeTint(sign)),
                                   style: StrokeStyle(lineWidth: zoom.points(1.4), lineJoin: .round))
                }
            }
            if trend.points.isEmpty {
                Text(language.text(trend.gaps.isEmpty ? "此时段暂无净变化" : "区间含监控中断"))
                    .font(zoom.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, zoom.points(4))
                    .background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 3))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            let range = brush?.range ?? {
                if case .range(let range) = presentedInspection { return range }
                return nil
            }()
            if let range, range.overlaps(domain) {
                let left = x(range.lowerBound), right = x(range.upperBound)
                Rectangle().fill(Color.accentColor.opacity(0.22))
                    .overlay { Rectangle().strokeBorder(Color.accentColor.opacity(0.65)) }
                    .frame(width: right - left, height: size.height)
                    .offset(x: left)
                    .allowsHitTesting(false)
            } else if case .point(let point) = presentedInspection, domain.contains(point) {
                Rectangle().fill(Color.accentColor.opacity(0.8))
                    .frame(width: 1, height: size.height)
                    .offset(x: x(point))
                    .allowsHitTesting(false)
            }
        }
        .modifier(TrendHover(select: select) { selected in
            let marker = CGPoint(x: x(selected.date), y: y(selected.netBytes))
            ZStack(alignment: .topLeading) {
                Circle().fill(MetricView.changeTint(selected.deltaBytes))
                    .frame(width: zoom.points(6), height: zoom.points(6))
                    .position(marker)
                TrendPointLabel(text: "\(time(selected.date, in: trend)) · \(language.signedBytes(selected.deltaBytes))",
                                point: marker, curves: [stepCurve()])
            }
        })
        .contentShape(Rectangle())
        let drag = DragGesture(minimumDistance: 0)
            .updating($draggingRange) { _, dragging, _ in dragging = true }
            .onChanged { value in
                let domain = brush?.domain ?? (trend.from...trend.through)
                let first = date(at: value.startLocation.x, in: domain), last = date(at: value.location.x, in: domain)
                brush = Brush(domain: domain, range: min(first, last)...max(first, last))
            }
            .onEnded { value in
                let domain = brush?.domain ?? (trend.from...trend.through)
                let first = date(at: value.startLocation.x, in: domain), last = date(at: value.location.x, in: domain)
                brush = nil
                guard abs(value.translation.width) >= 5, first != last else { return }
                inspection = .range(min(first, last)...max(first, last))
                selectingRange = false
            }
        return content
            .highPriorityGesture(drag, including: selectingRange ? .all : .subviews)
            .onChange(of: draggingRange) { _, active in if !active { brush = nil } }
            .simultaneousGesture(SpatialTapGesture().onEnded { value in
                guard !selectingRange else { return }
                inspection = .point(date(at: value.location.x, in: domain))
            }, including: selectingRange ? .subviews : .all)
    }

    private static func stepPaths(_ points: [ActivityTrendPoint], from startX: CGFloat, through endX: CGFloat,
                                  x: (Date) -> CGFloat, y: (Int64) -> CGFloat) -> [Int64: Path] {
        var paths: [Int64: Path] = [:]
        func append(from start: CGPoint, to end: CGPoint, level: Int64) {
            guard start != end else { return }
            let sign = level.signum()
            if paths[sign]?.currentPoint != start {
                paths[sign, default: Path()].move(to: start)
            }
            paths[sign, default: Path()].addLine(to: end)
        }

        var level: Int64 = 0
        var previous = CGPoint(x: startX, y: y(level))
        for point in points {
            let step = CGPoint(x: x(point.date), y: previous.y)
            let next = CGPoint(x: step.x, y: y(point.netBytes))
            append(from: previous, to: step, level: level)
            if level != 0, level.signum() == -point.netBytes.signum() {
                let zero = CGPoint(x: step.x, y: y(0))
                append(from: step, to: zero, level: level)
                append(from: zero, to: next, level: point.netBytes)
            } else {
                append(from: step, to: next, level: level == 0 ? point.netBytes : level)
            }
            level = point.netBytes
            previous = next
        }
        append(from: previous, to: CGPoint(x: endX, y: previous.y), level: level)
        return paths
    }

    private func time(_ date: Date, in trend: ActivityTrend) -> String {
        TrendTimeAxis.label(date, in: trend.from...trend.through, historical: viewport.historical != nil,
                            precise: trend.resolution == 1 || trend.through.timeIntervalSince(trend.from) <= 120,
                            language: language)
    }
}
