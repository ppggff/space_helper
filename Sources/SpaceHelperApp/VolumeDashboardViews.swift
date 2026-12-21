import SpaceHelperCore
import SwiftUI

struct DiskAvailabilityMetric: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var history: VolumeHistoryModel
    let interval: ChangeInterval
    let availableCapacity: Int64
    let totalCapacity: Int64
    var historical = false
    var historicalReport: VolumeCapacityReport?

    var body: some View {
        let report = historical ? historicalReport : history.reports[interval]
        let available = report?.latest.available ?? (historical ? 0 : availableCapacity)
        let capacity = report?.latest.capacity ?? (historical ? 0 : totalCapacity)
        let used = max(0, capacity - available)
        let percent = capacity > 0 ? UIFormat.percent(Double(used) / Double(capacity)) : nil
        let period = historical ? report.map {
            $0.latest.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: language.locale))
        } ?? "" : language.text(interval.label)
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
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var history: VolumeHistoryModel
    let interval: ChangeInterval
    let availableCapacity: Int64
    let totalCapacity: Int64
    let mounted: Bool
    var historical = false
    var historicalReport: VolumeCapacityReport?

    var body: some View {
        let report = historical ? historicalReport : history.reports[interval]
        let available = report?.latest.available ?? (historical ? 0 : availableCapacity)
        let capacity = report?.latest.capacity ?? (historical ? 0 : totalCapacity)
        let used = max(0, capacity - available)
        let valid = (historical || mounted) && capacity > 0
        let percent = valid ? UIFormat.percent(Double(used) / Double(capacity)) : nil
        let period = historical ? report.map {
            $0.latest.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: language.locale))
        } : language.text(interval.label)
        let delta = report?.occupiedChange
        let amount = delta.map { $0 == 0 ? language.bytes(0) : language.signedBytes($0) }
        let coverage = delta == nil ? language.text("历史不足")
            : report?.complete == false ? language.text("部分记录") : nil
        HStack(spacing: zoom.points(7)) {
            MetricView(title: language.text("磁盘已用"), value: valid ? language.bytes(used) : "—",
                       detail: percent.map { language.text("已用 \($0)") } ?? "")
            MetricView(title: language.text("磁盘可用"), value: valid || historical && report != nil ? language.bytes(available) : "—",
                       detail: historical || mounted ? "" : language.text("磁盘未挂载"))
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
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    @State private var expandsData = false
    private let sizeColumn = FileColumn("size", 76)

    var body: some View {
        let rows = VolumeDisplayRow.rows(for: report, includesAvailable: true)
        let total = max(1, rows.reduce(0) { $0 + Double($1.bytes) })
        FileColumnSizing("space-map-volumes", columns: [sizeColumn], reserved: 39) { layout in
            ScrollView {
                VStack(alignment: .leading, spacing: zoom.points(8)) {
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            ForEach(rows) { row in
                                Rectangle().fill(row.color.opacity(0.68))
                                    .frame(width: geometry.size.width * Double(row.bytes) / total)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .frame(height: zoom.points(12))
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: zoom.points(8)) {
                        ForEach(rows) { row in
                            if row.id == VolumeCapacitySample.dataMount {
                                Button { expandsData.toggle() } label: {
                                    rowLabel(row, sizeWidth: layout.width(sizeColumn))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityValue(language.text(expandsData ? "已展开" : "已折叠"))
                                if expandsData { dataDetails }
                            } else {
                                rowLabel(row, sizeWidth: layout.width(sizeColumn))
                            }
                        }
                    }
                    .overlay(alignment: .trailing) { layout.resizeRegion(sizeColumn, zoom: zoom) }

                    Text(language.text("各卷共用容器的可用空间。"))
                        .font(zoom.caption2).foregroundStyle(.secondary)
                }
                .font(zoom.caption)
                .padding(zoom.points(2))
            }
        }
    }

    private var dataDetails: some View {
        Text(language.text("系统保护路径的占用计入卷统计。"))
            .foregroundStyle(.secondary)
            .font(zoom.caption2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, zoom.points(29))
    }

    private func rowLabel(_ row: VolumeDisplayRow, sizeWidth: CGFloat) -> some View {
        HStack(spacing: zoom.points(6)) {
            Image(systemName: expandsData ? "chevron.down" : "chevron.right")
                .font(zoom.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: zoom.points(10))
                .opacity(row.id == VolumeCapacitySample.dataMount ? 1 : 0)
                .accessibilityHidden(true)
            Circle().fill(row.color.opacity(0.68)).frame(width: zoom.points(7), height: zoom.points(7))
                .accessibilityHidden(true)
            Text(language.text(row.name)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(language.bytes(row.bytes)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: zoom.points(sizeWidth), alignment: .trailing)
        }
    }
}

struct VolumeChangeTable: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    private let usedColumn = FileColumn("used", 70)
    private let changeColumn = FileColumn("change", 68)

    var body: some View {
        let rows = VolumeDisplayRow.rows(for: report, includesAvailable: false)
        FileColumnSizing("volume-changes", columns: [usedColumn, changeColumn], reserved: 24) { layout in
            VStack(alignment: .leading, spacing: 0) {
                row(language.text("卷"), used: language.text("已用"), change: language.text("变化"), layout: layout, heading: true)
                    .foregroundStyle(.secondary)
                    .frame(height: zoom.points(24))
                    .background(.quaternary.opacity(0.12))
                ScrollView {
                    VStack(alignment: .leading, spacing: zoom.points(6)) {
                        ForEach(rows) { volume in
                            row(language.text(volume.name), used: language.bytes(volume.bytes),
                                change: volume.change.map(language.signedBytes) ?? "—",
                                tint: volume.change.map(MetricView.changeTint) ?? .secondary, layout: layout)
                        }
                        if !report.complete {
                            Text(language.text("卷历史未覆盖完整区间"))
                                .foregroundStyle(.secondary)
                                .padding(.top, zoom.points(3))
                        }
                    }
                    .padding(.top, zoom.points(5))
                }
            }
        }
        .font(zoom.caption)
        .accessibilityIdentifier("volume-change-table")
    }

    private func row(_ name: String, used: String, change: String, tint: Color = .secondary,
                     layout: FileColumnLayout, heading: Bool = false) -> some View {
        HStack(spacing: zoom.points(8)) {
            Text(name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            layout.heading(usedColumn, zoom: zoom, resizable: heading) { Text(used) }
            layout.heading(changeColumn, zoom: zoom, resizable: heading) { Text(change).foregroundStyle(tint) }
        }
        .monospacedDigit()
        .padding(.horizontal, zoom.points(4))
    }
}
struct VolumeUsageSection: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    let history: VolumeHistoryModel
    let plotHeight: CGFloat
    let initialMB: Binding<Int>?
    var clearInspection: (() -> Void)?

    var body: some View {
        VolumeUsagePlot(report: report, history: history, plotHeight: plotHeight, initialMB: initialMB,
                        clearInspection: clearInspection) {
            summary
        }
        .id(ObjectIdentifier(history))
    }

    private var summary: some View {
        let peak = report.segments.joined().lazy.filter { !$0.isInterpolated }
            .max { $0.occupiedBytes < $1.occupiedBytes }
        let change = report.occupiedChange.map { $0 == 0 ? language.bytes(0) : language.signedBytes($0) } ?? "—"
        let highest = peak.map { language.bytes($0.occupiedBytes) } ?? "—"
        let notes = [language.text("已用空间变化") + " " + change, language.text("峰值占用") + " " + highest]
        let detail = language.text("变化") + " " + change + " · " + language.text("峰值") + " " + highest
        return TrendChartSummary(detail: detail,
                                 help: (notes + (peak.map { [sampleTime($0.date)] } ?? [])).joined(separator: " · ")) {
            HStack(spacing: zoom.points(5)) {
                Text(language.text("已用")).font(zoom.caption2).foregroundStyle(.secondary)
                Text(report.latestOccupiedBytes.map(language.bytes) ?? "—")
                    .font(zoom.subheadline.monospacedDigit().weight(.semibold))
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
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport

    var body: some View {
        let volume = VolumeDisplayRow.rows(for: report, includesAvailable: false)
            .max { ($0.change?.magnitude ?? 0) < ($1.change?.magnitude ?? 0) }
        HStack(spacing: zoom.points(6)) {
            Text(language.text("变化最大的卷")).foregroundStyle(.secondary)
            Spacer(minLength: zoom.points(4))
            if let volume, let change = volume.change, change != 0 {
                Text(language.text(volume.name)).lineLimit(1)
                Text(language.signedBytes(change)).monospacedDigit()
                    .foregroundStyle(MetricView.changeTint(change))
            } else {
                Text("—").foregroundStyle(.secondary)
            }
        }
        .font(zoom.caption2)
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
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    let history: VolumeHistoryModel
    let plotHeight: CGFloat
    let initialMB: Binding<Int>?
    var clearInspection: (() -> Void)?
    @ViewBuilder var summary: () -> Summary
    @State private var viewport = TrendViewport()
    @State private var historicalTrend: VolumeCapacityTrend?

    var body: some View {
        let end = report.latest.date
        let live = min(report.from, end - 1)...end
        let earliest = history.historyStart ?? live.lowerBound
        let liveTrend = VolumeCapacityTrend(range: live, segments: report.segments, complete: report.complete)
        let window = viewport.window(live: live, earliest: earliest)
        // Start the next read while the current buffer still spans the viewport.
        let request = window.map {
            VolumeCapacityTrend.bufferedRange(around: $0, within: min(earliest, live.lowerBound)...live.upperBound)
        }
        let source = historicalTrend ?? liveTrend
        let displayed = window.map { source.showing($0) } ?? liveTrend
        let loading = window.map { !source.covers($0) } ?? false
        let values = displayed.segments.joined().lazy.map(\.occupiedBytes)
        let minimum = values.min() ?? 0
        let maximum = values.max() ?? 0
        let scale = VolumeUsageScale(minimum: minimum, maximum: maximum)
        TrendChartFrame(viewport: $viewport, live: live, earliest: earliest, height: plotHeight,
                        values: Double(minimum)...Double(maximum), kind: .disk,
                        initialMB: initialMB, clearInspection: clearInspection, summary: summary) { axis in
            chart(displayed, isLoading: loading, scale: scale, axis: axis)
        }
        .task(id: request) {
            guard let request else {
                historicalTrend = nil
                return
            }
            guard let result = await history.trend(in: request), !Task.isCancelled else { return }
            historicalTrend = result
        }
    }

    private func chart(_ trend: VolumeCapacityTrend, isLoading: Bool, scale: VolumeUsageScale, axis: TrendAxis?) -> some View {
        let range = trend.range
        let detail = isLoading ? language.text("正在载入历史")
            : trend.segments.isEmpty ? language.text("此时段无样本")
            : trend.complete ? nil : language.text("部分区间无样本")
        return VStack(spacing: zoom.points(2)) {
            GeometryReader { geometry in
                let step = TrendSampling.interval(span: range.upperBound.timeIntervalSince(range.lowerBound),
                                                  width: geometry.size.width)
                let segments = trend.segments.map { segment in
                    TrendSampling.reduce(segment, seconds: step,
                                         time: { Int($0.date.timeIntervalSince1970) }, value: { $0.occupiedBytes })
                }
                plot(range: range, segments: segments, size: geometry.size, scale: scale, axis: axis)
                    .background(TrendAxisGrid(axis: axis).equatable())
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
        let inset = zoom.points(TrendTimeAxis.plotInset)
        let duration = max(1, range.upperBound.timeIntervalSince(range.lowerBound))
        let fraction = min(1, max(0, date.timeIntervalSince(range.lowerBound) / duration))
        return inset + max(0, width - 2 * inset) * fraction
    }

    private func plot(range: ClosedRange<Date>, segments: [[VolumeChartPoint]], size: CGSize,
                      scale: VolumeUsageScale, axis: TrendAxis?) -> some View {
        let inset = zoom.points(TrendTimeAxis.plotInset)
        let vertical = axis == nil ? inset : zoom.points(TrendAxis.verticalInset)
        func position(_ point: VolumeChartPoint) -> CGPoint {
            let fraction = axis.map { ($0.upper - Double(point.occupiedBytes)) / $0.span }
                ?? scale.position(of: point.occupiedBytes)
            return CGPoint(x: x(point.date, in: range, width: size.width),
                           y: vertical + max(0, size.height - 2 * vertical) * fraction)
        }
        let curves = segments.map { $0.map(position) }
        func select(_ hover: CGFloat?) -> VolumeChartPoint? {
            guard let hover, let index = curves.firstIndex(where: { line in
                guard let first = line.first, let last = line.last else { return false }
                return hover >= first.x - 3 && hover <= last.x + 3
            }) else { return nil }
            let line = curves[index]
            let segment = segments[index]
            // Reuse the projected coordinates. Stop after the closest real
            // sample; clipped endpoints only extend the line, not the data.
            var best: VolumeChartPoint?
            var distance = CGFloat.infinity
            for i in segment.indices where !segment[i].isInterpolated {
                let next = abs(line[i].x - hover)
                if next < distance {
                    best = segment[i]
                    distance = next
                } else if line[i].x >= hover { break }
            }
            return best
        }
        return Canvas { context, _ in
            let midline = Path { path in
                path.move(to: CGPoint(x: inset, y: size.height / 2))
                path.addLine(to: CGPoint(x: max(inset, size.width - inset), y: size.height / 2))
            }
            if axis == nil {
                context.stroke(midline, with: .color(.secondary.opacity(0.28)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            for positions in curves {
                guard let origin = positions.first else { continue }
                if positions.count == 1 {
                    context.fill(Path(ellipseIn: CGRect(x: origin.x - 2, y: origin.y - 2, width: 4, height: 4)),
                                 with: .color(.blue))
                } else {
                    let line = Path { $0.addLines(positions) }
                    context.stroke(line, with: .color(.blue), style: StrokeStyle(lineWidth: zoom.points(1.4), lineJoin: .round))
                }
            }
        }
        .modifier(TrendHover(select: select) { selected in
            let marker = position(selected)
            ZStack(alignment: .topLeading) {
                Path(ellipseIn: CGRect(x: marker.x - 2.5, y: marker.y - 2.5, width: 5, height: 5))
                    .fill(.blue)
                TrendPointLabel(text: time(selected.date, in: range) + " · " + language.bytes(selected.occupiedBytes),
                                point: marker, curves: curves)
            }
        })
    }
}
