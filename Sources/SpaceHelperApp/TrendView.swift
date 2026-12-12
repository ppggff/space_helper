import SwiftUI
import SpaceHelperCore

struct TrendView<Summary: View>: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var model: IndexViewModel
    let plotHeight: CGFloat
    @ViewBuilder var summary: () -> Summary
    @State private var hoverX: CGFloat?
    @State private var viewport = TrendViewport()
    @State private var requestedHistory: ClosedRange<Date>?
    @State private var historyTrend: ActivityTrend?
    @State private var historyTask: Task<Void, Never>?

    var body: some View {
        let now = model.changeReferenceDate ?? Date()
        let earliest = model.trendHistoryStart(now: now) ?? now
        let current = model.directoryTrend
        let end = current?.through ?? now
        let start = current?.from ?? max(earliest, end - (model.changeInterval.seconds ?? 3600))
        let live = min(start, end - 1)...end
        let range = viewport.window(live: live, earliest: earliest)
        let trend = range == nil ? current : historyTrend ?? current
        TrendChartFrame(viewport: $viewport, live: live, earliest: earliest, height: plotHeight, summary: summary) {
            chart(trend)
                .accessibilityIdentifier("file-activity-trend")
        }
        .onChange(of: range, initial: true) { _, range in
            requestedHistory = range
            if range == nil { historyTrend = nil }
            readHistory()
        }
        .onDisappear {
            historyTask?.cancel()
            historyTask = nil
            requestedHistory = nil
            historyTrend = nil
        }
    }

    private func readHistory() {
        guard historyTask == nil, let range = requestedHistory else { return }
        historyTask = Task {
            let trend = await model.historicalTrend(in: range, now: Date())
            guard !Task.isCancelled else { return }
            historyTask = nil
            guard let latest = requestedHistory else { return }
            if let trend { historyTrend = trend }
            if latest != range { readHistory() }
        }
    }

    @ViewBuilder private func chart(_ trend: ActivityTrend?) -> some View {
        if let trend {
            VStack(spacing: 2) {
                GeometryReader { geometry in
                    plot(trend, size: geometry.size)
                }
                TrendTimeAxis(start: time(trend.from, in: trend), end: time(trend.through, in: trend),
                              detail: trend.resolution > 1 ? language.text(trend.resolution == 60 ? "按分钟" : "按小时") : nil)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(trend.points.last.map {
                language.text("净变化趋势，\(trend.points.count) 条变化，\(time($0.date, in: trend))，\(language.signedBytes($0.deltaBytes))")
            } ?? language.text(trend.gaps.isEmpty ? "此时段暂无净变化" : "区间含监控中断"))
        } else {
            Text(language.text("此时段暂无净变化"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func plot(_ trend: ActivityTrend, size: CGSize) -> some View {
        let inset = TrendTimeAxis.plotInset
        let plotWidth = max(0, size.width - 2 * inset)
        let plotHeight = max(0, size.height - 2 * inset)
        let duration = max(1, trend.through.timeIntervalSince(trend.from))
        let values = trend.points.map(\.netBytes)
        let minimum = Double(min(0, values.min() ?? 0))
        let maximum = Double(max(0, values.max() ?? 0))
        let span = max(1, maximum - minimum)
        func x(_ date: Date) -> CGFloat {
            inset + plotWidth * min(1, max(0, date.timeIntervalSince(trend.from) / duration))
        }
        func y(_ value: Int64) -> CGFloat {
            inset + plotHeight * (maximum - Double(value)) / span
        }
        let selected = hoverX.flatMap { position in
            trend.points.min { abs(x($0.date) - position) < abs(x($1.date) - position) }
        } ?? (trend.points.count == 1 ? trend.points.first : nil)
        let marker = selected.map { CGPoint(x: x($0.date), y: y($0.netBytes)) }
        return ZStack(alignment: .topLeading) {
            ForEach(trend.gaps.indices, id: \.self) { index in
                let gap = trend.gaps[index]
                Rectangle().fill(.secondary.opacity(0.12))
                    .frame(width: x(gap.upperBound) - x(gap.lowerBound), height: size.height)
                    .offset(x: x(gap.lowerBound))
            }
            Path { path in
                path.move(to: CGPoint(x: inset, y: y(0)))
                path.addLine(to: CGPoint(x: inset + plotWidth, y: y(0)))
            }
            .stroke(.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            Canvas { context, _ in
                let paths = Self.stepPaths(trend.points, from: inset, through: inset + plotWidth, x: x, y: y)
                for sign in [Int64(0), -1, 1] {
                    guard let path = paths[sign] else { continue }
                    context.stroke(path, with: .color(MetricView.changeTint(sign)),
                                   style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
                }
            }
            if let selected, let marker {
                Circle().fill(MetricView.changeTint(selected.deltaBytes))
                    .frame(width: 6, height: 6)
                    .position(marker)
            }
            if trend.points.isEmpty {
                Text(language.text(trend.gaps.isEmpty ? "此时段暂无净变化" : "区间含监控中断"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 3))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .overlay {
            if let selected, let marker {
                TrendPointLabel(text: "\(time(selected.date, in: trend)) · \(language.signedBytes(selected.deltaBytes))", point: marker)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): hoverX = location.x
            case .ended: hoverX = nil
            }
        }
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
                            precise: trend.resolution == 1, language: language)
    }
}
