import SwiftUI
import SpaceHelperCore

struct TrendView<Summary: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let plotHeight: CGFloat
    let initialMB: Binding<Int>?
    @Binding var inspection: TrendInspection
    var presentedInspection: TimelineSelection?
    var historicalDirectory: String? = nil
    var historicalTrend: ActivityTrendHistory?
    @ViewBuilder var summary: () -> Summary
    private var viewport: TrendViewport { inspection.viewport }
    @State private var history: ActivityTrendHistory?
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
        let limits = inspection.limits(live: live, earliest: earliest)
        let window = viewport.window(live: limits, earliest: limits.lowerBound)
        let displayWindow = window ?? (requested == nil ? nil : live)
        let visible = displayWindow.flatMap { range in
            snapshot?.window(range) ?? (requested == nil ? current?.preview(in: range) : nil)
        }
        let trend = requested == nil ? visible?.trend ?? current ?? ActivityTrend.empty(in: window ?? live) : visible?.trend
        let range = visible?.scale ?? trend?.points.reduce(0.0...0.0) { range, point in
            let value = Double(point.netBytes)
            return min(range.lowerBound, value)...max(range.upperBound, value)
        }
        TrendChartFrame(inspection: $inspection, live: live, earliest: earliest, height: plotHeight,
                        values: range ?? 0...0, kind: .folder, initialMB: initialMB,
                        canSelect: trend != nil, summary: summary) { axis in
            chart(trend, scale: range, axis: axis, limits: limits)
                .accessibilityIdentifier("file-activity-trend")
        }
        .task(id: browsing) {
            guard browsing else {
                history = nil
                return
            }
            let result = await model.queries.chartHistory(now: now, directory: model.currentDirectoryPath)
            if !Task.isCancelled { history = result }
        }
    }

    @ViewBuilder private func chart(_ trend: ActivityTrend?, scale: ClosedRange<Double>?, axis: TrendAxis?, limits: ClosedRange<Date>) -> some View {
        if let trend, let scale {
            TrendPlotArea(domain: trend.from...trend.through, axis: axis, historical: viewport.historical != nil,
                          precise: trend.resolution == 1) { size, time in
                plot(trend, scale: scale, axis: axis, size: size, time: time, limits: limits)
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

    private func plot(_ source: ActivityTrend, scale: ClosedRange<Double>, axis: TrendAxis?, size: CGSize,
                      time: TrendTimeScale, limits: ClosedRange<Date>) -> some View {
        let trend = source.sampled(width: size.width)
        let inset = time.inset
        let vertical = axis == nil ? inset : zoom.points(TrendAxis.verticalInset)
        let plotWidth = time.width
        let plotHeight = max(0, size.height - 2 * vertical)
        let minimum = axis?.lower ?? scale.lowerBound
        let maximum = axis?.upper ?? scale.upperBound
        let span = max(1, maximum - minimum)
        let x = time.x
        func y(_ value: Int64) -> CGFloat {
            vertical + plotHeight * (maximum - Double(value)) / span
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
        return ZStack(alignment: .topLeading) {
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
        }
        .modifier(TrendPlotInteraction(inspection: $inspection, source: .directory, scale: time, limits: limits,
                                       presented: presentedInspection, sample: source.observation, sampleDate: \.date) { selected in
            let marker = CGPoint(x: x(selected.date), y: y(selected.netBytes))
            ZStack(alignment: .topLeading) {
                Circle().fill(MetricView.changeTint(selected.observationDelta))
                    .frame(width: zoom.points(6), height: zoom.points(6))
                    .position(marker)
                TrendPointLabel(text: "\(self.time(selected.date, in: trend)) · \(language.signedBytes(selected.observationDelta))",
                                point: marker, curves: [stepCurve()])
            }
        })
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
