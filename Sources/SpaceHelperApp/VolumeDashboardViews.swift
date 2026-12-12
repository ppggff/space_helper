import SwiftUI

struct DiskAvailabilityMetric: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var history: VolumeHistoryModel
    let interval: ChangeInterval
    let availableCapacity: Int64
    let totalCapacity: Int64

    var body: some View {
        let report = history.reports[interval]
        let available = report?.latest.available ?? availableCapacity
        let capacity = report?.latest.capacity ?? totalCapacity
        let used = max(0, capacity - available)
        let percent = capacity > 0 ? UIFormat.percent(Double(used) / Double(capacity)) : nil
        let period = language.text(interval.label)
        let delta = report?.availableChange
        let amount = delta.map { $0 == 0 ? language.bytes(0) : language.signedBytes($0) }
        let coverage = delta == nil ? language.text("历史不足")
            : report?.complete == false ? language.text("部分记录") : nil
        let usage = percent.map { language.text("已用 \(language.bytes(used)) · \($0)") }
        return MetricView(title: language.text("磁盘可用"),
                          value: capacity > 0 || report != nil ? language.bytes(available) : "—",
                          detail: detail(period: period, delta: delta, amount: amount, coverage: coverage),
                          badge: percent.map { language.text("已用 \($0)") })
            .help([usage, period, amount, coverage].compactMap { $0 }.joined(separator: " · "))
    }

    private func detail(period: String, delta: Int64?, amount: String?, coverage: String?) -> Text {
        guard let delta, let amount else {
            return Text(verbatim: [period, coverage].compactMap { $0 }.joined(separator: " · "))
        }
        let value = Text(verbatim: amount).foregroundStyle(MetricView.changeTint(-delta))
        let suffix = coverage.map { " · " + $0 } ?? ""
        return Text("\(period) · \(value)\(suffix)")
    }
}

struct DiskMetrics: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var history: VolumeHistoryModel
    let interval: ChangeInterval
    let availableCapacity: Int64
    let totalCapacity: Int64
    let mounted: Bool

    var body: some View {
        let report = history.reports[interval]
        let available = report?.latest.available ?? availableCapacity
        let capacity = report?.latest.capacity ?? totalCapacity
        let used = max(0, capacity - available)
        let valid = mounted && capacity > 0
        let percent = valid ? UIFormat.percent(Double(used) / Double(capacity)) : nil
        let period = language.text(interval.label)
        let delta = report?.occupiedChange
        let amount = delta.map { $0 == 0 ? language.bytes(0) : language.signedBytes($0) }
        let coverage = delta == nil ? language.text("历史不足")
            : report?.complete == false ? language.text("部分记录") : nil
        HStack(spacing: 7) {
            MetricView(title: language.text("磁盘已用"), value: valid ? language.bytes(used) : "—",
                       detail: percent.map { language.text("已用 \($0)") } ?? "")
            MetricView(title: language.text("磁盘可用"), value: valid ? language.bytes(available) : "—",
                       detail: mounted ? "" : language.text("磁盘未挂载"))
            MetricView(title: language.text("磁盘总容量"), value: valid ? language.bytes(capacity) : "—", detail: "")
            MetricView(title: language.text("已用空间变化"), value: amount ?? "—",
                       detail: [period, coverage].compactMap { $0 }.joined(separator: " · "),
                       tint: MetricView.changeTint(delta ?? 0))
        }
    }
}

private struct VolumeDisplayRow: Identifiable {
    let id: String
    let bytes: Int64
    let change: Int64?
    let color: Color

    var name: String.LocalizationValue {
        switch id {
        case VolumeCapacitySample.dataMount: "Data 卷"
        case "/": "macOS 系统卷"
        case "/System/Volumes/VM": "虚拟内存（VM 卷）"
        case "/System/Volumes/Preboot": "Preboot 卷"
        case "/Volumes/Recovery", "/System/Volumes/Recovery": "恢复卷"
        case "/System/Volumes/Update": "更新卷"
        case "available": "共享可用空间"
        case "remaining": "其余容器占用"
        default: String.LocalizationValue(String(id.split(separator: "/").last ?? Substring(id)))
        }
    }

    static func rows(for report: VolumeCapacityReport, includesAvailable: Bool) -> [Self] {
        let volumes = report.latest.used.sorted {
            if $0.key == VolumeCapacitySample.dataMount { return $1.key != VolumeCapacitySample.dataMount }
            if $1.key == VolumeCapacitySample.dataMount { return false }
            return $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }
        let colors: [Color] = [.blue, .indigo, .teal, .purple, .brown, .mint]
        var rows = volumes.enumerated().map { offset, item in
            Self(id: item.key, bytes: item.value, change: report.usedChanges[item.key],
                 color: colors[offset % colors.count])
        }
        if includesAvailable {
            if let capacity = report.latest.capacity, capacity > report.latest.available {
                var remaining = capacity - report.latest.available
                for row in rows { remaining = max(0, remaining - min(remaining, row.bytes)) }
                if remaining > 0 {
                    rows.append(Self(id: "remaining", bytes: remaining, change: nil, color: .secondary))
                }
            }
            rows.append(Self(id: "available", bytes: report.latest.available, change: report.availableChange, color: .gray))
        }
        return rows
    }
}

struct DiskSpaceDistribution: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    @State private var expandsData = false

    var body: some View {
        let rows = VolumeDisplayRow.rows(for: report, includesAvailable: true)
        let total = max(1, rows.reduce(0) { $0 + Double($1.bytes) })
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        ForEach(rows) { row in
                            Rectangle().fill(row.color.opacity(0.68))
                                .frame(width: geometry.size.width * Double(row.bytes) / total)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .frame(height: 12)
                .accessibilityHidden(true)

                ForEach(rows) { row in
                    if row.id == VolumeCapacitySample.dataMount {
                        Button { expandsData.toggle() } label: {
                            rowLabel(row)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(language.text(expandsData ? "已展开" : "已折叠"))
                        if expandsData {
                            dataDetails
                        }
                    } else {
                        rowLabel(row)
                    }
                }
                Text(language.text("各卷共用容器的可用空间。"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .font(.caption)
            .padding(2)
        }
    }

    private var dataDetails: some View {
        Text(language.text("系统保护路径的占用计入卷统计。"))
            .foregroundStyle(.secondary)
            .font(.caption2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 29)
    }

    private func rowLabel(_ row: VolumeDisplayRow) -> some View {
        HStack(spacing: 6) {
            Image(systemName: expandsData ? "chevron.down" : "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 10)
                .opacity(row.id == VolumeCapacitySample.dataMount ? 1 : 0)
                .accessibilityHidden(true)
            Circle().fill(row.color.opacity(0.68)).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(language.text(row.name)).lineLimit(1)
            Spacer(minLength: 4)
            Text(language.bytes(row.bytes)).monospacedDigit().lineLimit(1)
        }
    }
}

struct VolumeChangeTable: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row(language.text("卷"), used: language.text("已用"), change: language.text("变化"))
                .foregroundStyle(.secondary)
                .frame(height: 24)
                .background(.quaternary.opacity(0.12))
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(VolumeDisplayRow.rows(for: report, includesAvailable: false)) { volume in
                        row(language.text(volume.name), used: language.bytes(volume.bytes),
                            change: volume.change.map(language.signedBytes) ?? "—",
                            tint: volume.change.map(MetricView.changeTint) ?? .secondary)
                    }
                    if !report.complete {
                        Text(language.text("卷历史未覆盖完整区间"))
                            .foregroundStyle(.secondary)
                            .padding(.top, 3)
                    }
                }
                .padding(.top, 5)
            }
        }
        .font(.caption)
        .accessibilityIdentifier("volume-change-table")
    }

    private func row(_ name: String, used: String, change: String, tint: Color = .secondary) -> some View {
        HStack(spacing: 8) {
            Text(name).lineLimit(1)
            Spacer(minLength: 4)
            Text(used).lineLimit(1).frame(width: 70, alignment: .trailing)
            Text(change).lineLimit(1).foregroundStyle(tint).frame(width: 68, alignment: .trailing)
        }
        .monospacedDigit()
        .padding(.horizontal, 4)
    }
}
struct VolumeUsageSection: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    let history: VolumeHistoryModel
    let plotHeight: CGFloat

    var body: some View {
        VolumeUsagePlot(report: report, history: history, plotHeight: plotHeight) {
            summary
        }
    }

    private var summary: some View {
        let peak = report.segments.joined().lazy.filter { !$0.isInterpolated }
            .max { $0.occupiedBytes < $1.occupiedBytes }
        let change = report.occupiedChange.map { $0 == 0 ? language.bytes(0) : language.signedBytes($0) } ?? "—"
        let highest = peak.map { language.bytes($0.occupiedBytes) } ?? "—"
        let notes = [language.text("已用空间变化") + " " + change, language.text("峰值占用") + " " + highest]
        return TrendChartSummary(detail: notes.joined(separator: " · "),
                                 help: (notes + (peak.map { [sampleTime($0.date)] } ?? [])).joined(separator: " · ")) {
            HStack(spacing: 5) {
                Text(language.text("已用")).font(.caption2).foregroundStyle(.secondary)
                Text(report.latestOccupiedBytes.map(language.bytes) ?? "—")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .layoutPriority(1)
            }
            .lineLimit(1)
        }
    }

    private func sampleTime(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                                       time: .shortened, locale: language.locale))
    }
}

struct VolumeChangeHighlight: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport

    var body: some View {
        let volume = VolumeDisplayRow.rows(for: report, includesAvailable: false)
            .max { ($0.change?.magnitude ?? 0) < ($1.change?.magnitude ?? 0) }
        HStack(spacing: 6) {
            Text(language.text("变化最大的卷")).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if let volume, let change = volume.change, change != 0 {
                Text(language.text(volume.name)).lineLimit(1)
                Text(language.signedBytes(change)).monospacedDigit()
                    .foregroundStyle(MetricView.changeTint(change))
            } else {
                Text("—").foregroundStyle(.secondary)
            }
        }
        .font(.caption2)
    }
}

struct VolumeUsageScale {
    let lower: Double
    let upper: Double

    init(minimum: Int64, maximum: Int64) {
        // Leave room for ordinary writes to move the line without rescaling
        // the entire chart's height to a few megabytes of churn.
        let step = Double(256 * 1024 * 1024)
        let low = floor(Double(minimum) / step)
        let high = ceil(Double(maximum) / step)
        let padding = floor(max(0, 4 - (high - low)) / 2)
        let bottom = max(0, low - padding)
        lower = bottom * step
        upper = max(high, bottom + 4) * step
    }

    func position(of bytes: Int64) -> Double {
        (upper - Double(bytes)) / (upper - lower)
    }
}

private struct VolumeUsagePlot<Summary: View>: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    let history: VolumeHistoryModel
    let plotHeight: CGFloat
    @ViewBuilder var summary: () -> Summary
    @State private var hover: CGFloat?
    @State private var viewport = TrendViewport()
    @State private var historicalTrend: VolumeCapacityTrend?
    @State private var displayedTrend: VolumeCapacityTrend?

    var body: some View {
        let end = report.latest.date
        let live = min(report.from, end - 1)...end
        let earliest = history.historyStart ?? live.lowerBound
        let liveTrend = VolumeCapacityTrend(range: live, segments: report.segments, complete: report.complete)
        let window = viewport.window(live: live, earliest: earliest)
        let request = window.flatMap { window in
            historicalTrend?.covers(window) == true ? nil : VolumeCapacityTrend.bufferedRange(
                around: window, within: min(earliest, live.lowerBound)...live.upperBound
            )
        }
        // Keep the previous plotted window while a new range is loading.
        let displayed = window == nil ? liveTrend : displayedTrend ?? liveTrend
        TrendChartFrame(viewport: $viewport, live: live, earliest: earliest, height: plotHeight, summary: summary) {
            chart(displayed, isLoading: request != nil)
        }
        .onChange(of: window, initial: true) { updateDisplayedTrend(for: window) }
        .task(id: request) {
            guard let request else { return }
            guard let result = await history.trend(in: request), !Task.isCancelled else { return }
            historicalTrend = result
            updateDisplayedTrend(for: viewport.window(live: live, earliest: earliest))
        }
    }

    private func updateDisplayedTrend(for window: ClosedRange<Date>?) {
        if let window, let historicalTrend, historicalTrend.covers(window) {
            displayedTrend = historicalTrend.showing(window)
        } else if window == nil {
            displayedTrend = nil
        }
    }

    private func chart(_ trend: VolumeCapacityTrend, isLoading: Bool) -> some View {
        let range = trend.range
        let detail = isLoading ? language.text("正在载入历史")
            : trend.segments.isEmpty ? language.text("此时段无样本")
            : trend.complete ? nil : language.text("部分区间无样本")
        return VStack(spacing: 2) {
            GeometryReader { geometry in
                let selected = selectedPoint(in: trend, width: geometry.size.width)
                plot(range: range, segments: trend.segments, selected: selected, size: geometry.size)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location): hover = location.x
                        case .ended: hover = nil
                        }
                    }
            }
            TrendTimeAxis(start: time(range.lowerBound, in: range), end: time(range.upperBound, in: range), detail: detail)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(language.text("磁盘已用空间趋势"))
        .accessibilityValue(trend.segments.last?.last.map { language.bytes($0.occupiedBytes) } ?? language.text("此时段无样本"))
        .accessibilityIdentifier("disk-availability-trend")
    }

    private func time(_ date: Date, in range: ClosedRange<Date>) -> String {
        TrendTimeAxis.label(date, in: range, historical: viewport.historical != nil,
                            precise: range.upperBound.timeIntervalSince(range.lowerBound) <= 120, language: language)
    }

    private func x(_ date: Date, in range: ClosedRange<Date>, width: CGFloat) -> CGFloat {
        let inset = TrendTimeAxis.plotInset
        let duration = max(1, range.upperBound.timeIntervalSince(range.lowerBound))
        let fraction = min(1, max(0, date.timeIntervalSince(range.lowerBound) / duration))
        return inset + max(0, width - 2 * inset) * fraction
    }

    private func selectedPoint(in trend: VolumeCapacityTrend, width: CGFloat) -> VolumeChartPoint? {
        guard let hover else { return nil }
        func position(_ point: VolumeChartPoint) -> CGFloat { x(point.date, in: trend.range, width: width) }
        return trend.segments.first { segment in
            guard let first = segment.first, let last = segment.last else { return false }
            return hover >= position(first) - 3 && hover <= position(last) + 3
        }?.lazy.filter { !$0.isInterpolated }
            .min { abs(position($0) - hover) < abs(position($1) - hover) }
    }

    private func plot(range: ClosedRange<Date>, segments: [[VolumeChartPoint]],
                      selected: VolumeChartPoint?, size: CGSize) -> some View {
        let values = segments.joined().map(\.occupiedBytes)
        let scale = VolumeUsageScale(minimum: values.min() ?? 0, maximum: values.max() ?? 0)
        let inset = TrendTimeAxis.plotInset
        func position(_ point: VolumeChartPoint) -> CGPoint {
            CGPoint(x: x(point.date, in: range, width: size.width),
                    y: inset + max(0, size.height - 2 * inset) * scale.position(of: point.occupiedBytes))
        }
        let marker = selected.map(position)
        return Canvas { context, _ in
            let midline = Path { path in
                path.move(to: CGPoint(x: inset, y: size.height / 2))
                path.addLine(to: CGPoint(x: max(inset, size.width - inset), y: size.height / 2))
            }
            context.stroke(midline, with: .color(.secondary.opacity(0.28)),
                           style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            for segment in segments {
                let positions = segment.map(position)
                guard let origin = positions.first else { continue }
                if positions.count == 1 {
                    context.fill(Path(ellipseIn: CGRect(x: origin.x - 2, y: origin.y - 2, width: 4, height: 4)),
                                 with: .color(.blue))
                } else {
                    let line = Path { $0.addLines(positions) }
                    context.stroke(line, with: .color(.blue), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
                }
            }
            if let point = marker {
                context.fill(Path(ellipseIn: CGRect(x: point.x - 2.5, y: point.y - 2.5, width: 5, height: 5)),
                             with: .color(.blue))
            }
        }
        .overlay {
            if let selected, let marker {
                TrendPointLabel(text: time(selected.date, in: range) + " · " + language.bytes(selected.occupiedBytes), point: marker)
            }
        }
    }
}
