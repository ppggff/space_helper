import SpaceHelperCore
import SwiftUI

struct DiskAvailabilityMetric: View {
    @Environment(\.interfaceLanguage) private var language
    let disk: DiskReading
    let others: [DiskReading]
    @ObservedObject var history: VolumeHistoryModel
    let model: IndexViewModel
    let showInPanels: () -> Void
    var historical = false
    var historicalReport: VolumeCapacityReport?
    @State private var showsDisks = false

    var body: some View {
        let interval = model.changeInterval
        let report = historical ? historicalReport : history.reports[interval]
        let away = !historical && disk.isAway
        let available = report?.latest.available ?? (historical ? 0 : disk.model?.availableCapacity ?? 0)
        let capacity = report?.latest.capacity ?? (historical ? 0 : disk.model?.totalCapacity ?? 0)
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
        return SecondDiskReading(others: historical ? [] : others, choice: model.secondDisk) { second in
            Button { showsDisks = true } label: {
                MetricView(title: language.text("可用"),
                           value: away ? language.text("未连接") : capacity > 0 || report != nil ? language.bytes(available) : "—",
                           detail: away ? Text(verbatim: DiskGroupHeading.awayText(report, language)) : detail(period: period, delta: delta, amount: amount, coverage: coverage),
                           badge: away ? "" : percent.map { language.text("已用 \($0)") } ?? "", titleName: disk.name,
                           side: second.map { ($0.name, $0.shortReading(in: language)) })
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(([disk.name] + [usage, period, amount, coverage].compactMap { $0 }).joined(separator: " · ")
                + (second.map { "\n\($0.name) · \($0.reading(in: language))" } ?? ""))
        }
        .accessibilityIdentifier("disk-metric")
        .popover(isPresented: $showsDisks, arrowEdge: .bottom) {
            DiskList(own: disk, others: others, model: model, showInPanels: showInPanels)
        }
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

/// The same disk order and readings feed both panels. An absent historical reading stays absent.
@MainActor struct DiskGroup: Identifiable {
    let disk: DiskReading
    let report: VolumeCapacityReport?
    let isSelection: Bool
    nonisolated var id: String { disk.id }
    var used: Int64? { report?.latestOccupiedBytes }
    var change: Int64? { disk.isAway && !isSelection ? nil : report?.occupiedChange }
    var distribution: [VolumeDisplayRow] { report.map { VolumeDisplayRow.rows(for: $0, includesAvailable: true) } ?? [] }

    static func groups(_ disks: [DiskReading], report: (DiskReading) -> VolumeCapacityReport?, isSelection: Bool) -> [Self] {
        disks.map { Self(disk: $0, report: report($0), isSelection: isSelection) }
    }
}

struct VolumeDisplayRow: Identifiable {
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
        case "available": "磁盘可用空间"
        case "sharedAvailable": "共享可用空间"
        case "used": "已用空间"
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
                    // Only APFS reports volumes that share the space.
                    rows.append(Self(id: volumes.isEmpty ? "used" : "remaining", bytes: remaining,
                                     change: volumes.isEmpty ? report.occupiedChange : nil, color: volumes.isEmpty ? .blue : .secondary))
                }
            }
            rows.append(Self(id: volumes.count > 1 ? "sharedAvailable" : "available",
                             bytes: report.latest.available, change: report.availableChange, color: .gray))
        }
        return rows
    }
}

struct DiskSpaceDistribution: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let disks: [DiskReading]
    let report: (DiskReading) -> VolumeCapacityReport?
    let isSelection: Bool
    @State private var expandsData = false
    private let sizeColumn = FileColumn("size", 76)

    var body: some View {
        FileColumnSizing("space-map-volumes", columns: [sizeColumn], reserved: 39) { layout in
            ScrollView {
                VStack(alignment: .leading, spacing: zoom.points(8)) {
                    ForEach(DiskGroup.groups(disks, report: report, isSelection: isSelection)) { group in
                        let disk = group.disk, report = group.report
                        if disks.count > 1 || disk.isAway { DiskGroupHeading(disk: disk, report: report, isSelection: isSelection) }
                        if report != nil {
                            volumes(group.distribution, layout: layout)
                        } else {
                            Text(language.text(isSelection ? "此区间无历史读数" : "磁盘容量历史积累中"))
                                .font(zoom.caption2).foregroundStyle(.secondary)
                        }
                    }
                    if disks.contains(where: { (report($0)?.latest.used.count ?? 0) > 1 }) {
                        Text(language.text("各卷共用容器的可用空间。"))
                            .font(zoom.caption2).foregroundStyle(.secondary)
                    }
                }
                .font(zoom.caption)
                .padding(zoom.points(2))
            }
        }
    }

    @ViewBuilder private func volumes(_ rows: [VolumeDisplayRow], layout: FileColumnLayout) -> some View {
        let total = max(1, rows.reduce(0) { $0 + Double($1.bytes) })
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
    let disks: [DiskReading]
    let report: (DiskReading) -> VolumeCapacityReport?
    let isSelection: Bool
    private let usedColumn = FileColumn("used", 70)
    private let changeColumn = FileColumn("change", 68)

    var body: some View {
        FileColumnSizing("volume-changes", columns: [usedColumn, changeColumn], reserved: 24) { layout in
            VStack(alignment: .leading, spacing: 0) {
                row(language.text("卷"), used: language.text("已用"), change: language.text("变化"), layout: layout, heading: true)
                    .foregroundStyle(.secondary)
                    .frame(height: zoom.points(24))
                    .background(.quaternary.opacity(0.12))
                ScrollView {
                    VStack(alignment: .leading, spacing: zoom.points(6)) {
                        ForEach(DiskGroup.groups(disks, report: report, isSelection: isSelection)) { group in
                            let disk = group.disk, report = group.report
                            if disks.count > 1 || disk.isAway || report?.latest.used.isEmpty == true { total(group, layout: layout) }
                            if let report {
                                volumes(report, isAway: disk.isAway && !isSelection, layout: layout)
                            } else {
                                Text(language.text(isSelection ? "此区间无历史读数" : "磁盘容量历史积累中")).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, zoom.points(5))
                }
            }
        }
        .font(zoom.caption)
        .accessibilityIdentifier("volume-change-table")
    }

    /// The change of a disk that is away ended before the shown time.
    private func total(_ group: DiskGroup, layout: FileColumnLayout) -> some View {
        let disk = group.disk, report = group.report, change = group.change
        return VStack(alignment: .leading, spacing: zoom.points(1)) {
            row(disk.name, used: group.used.map(language.bytes) ?? "—", change: change.map(language.signedBytes) ?? "—",
                tint: change.map(MetricView.changeTint) ?? .secondary, layout: layout).fontWeight(.semibold)
            if !isSelection, disk.isAway {
                Text(verbatim: DiskGroupHeading.awayText(report, language)).font(zoom.caption2).foregroundStyle(.secondary).padding(.horizontal, zoom.points(4))
            }
        }
        .help(disk.path)
        .accessibilityIdentifier("disk-group")
    }

    @ViewBuilder private func volumes(_ report: VolumeCapacityReport, isAway: Bool, layout: FileColumnLayout) -> some View {
        let rows = VolumeDisplayRow.rows(for: report, includesAvailable: false)
        // When grouped, show a breakdown only for multiple volumes. The disk total includes container overhead.
        if disks.count == 1 || rows.count > 1 {
            ForEach(rows) { volume in
                let change = isAway ? nil : volume.change
                row(language.text(volume.name), used: language.bytes(volume.bytes), change: change.map(language.signedBytes) ?? "—",
                    tint: change.map(MetricView.changeTint) ?? .secondary, layout: layout)
                    .padding(.leading, disks.count > 1 ? zoom.points(10) : 0)
            }
        }
        if rows.isEmpty, disks.count == 1 {
            Text(language.text("此读数仅保留磁盘总量")).foregroundStyle(.secondary)
        } else if !report.complete, !isAway {
            Text(language.text("卷历史未覆盖完整区间"))
                .foregroundStyle(.secondary)
                .padding(.top, zoom.points(3))
        }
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
    let liveReport: VolumeCapacityReport
    let history: VolumeHistoryModel
    let plotHeight: CGFloat
    let initialMB: Binding<Int>?
    @Binding var inspection: TrendInspection
    let presented: TimelineSelection?
    let selectedReport: VolumeCapacityReport?
    /// The current time if the disk is away. The chart then ends without samples.
    var awayUntil: Date?
    var diskMenu: DiskCurveMenu?

    var body: some View {
        VolumeUsagePlot(report: liveReport, history: history, plotHeight: plotHeight, initialMB: initialMB,
                        inspection: $inspection, presented: presented, awayUntil: awayUntil, diskMenu: diskMenu) {
            summary
        }
        .id(ObjectIdentifier(history))
    }

    @ViewBuilder private var summary: some View {
        if let report = presented == nil ? liveReport : selectedReport {
            volumeSummary(report)
        } else {
            Text(language.text("此区间无历史读数")).font(zoom.caption2).foregroundStyle(.secondary)
        }
    }

    private func volumeSummary(_ report: VolumeCapacityReport) -> some View {
        let peak = report.segments.joined().lazy.filter { !$0.isInterpolated }
            .max { $0.occupiedBytes < $1.occupiedBytes }
        let change = report.occupiedChange.map { $0 == 0 ? language.bytes(0) : language.signedBytes($0) } ?? "—"
        let highest = peak.map { language.bytes($0.occupiedBytes) } ?? "—"
        let notes = [language.text("已用空间变化") + " " + change, language.text("峰值占用") + " " + highest]
        let detail: String
        switch presented {
        case .point: detail = sampleTime(report.latest.date)
        case .range: detail = sampleTime(report.from) + " – " + sampleTime(report.latest.date) + " · " + change
        case nil where awayUntil != nil:
            return TrendChartSummary(detail: DiskGroupHeading.awayText(report, language), help: DiskGroupHeading.awayText(report, language)) { used(report) }
        case nil: detail = language.text("变化") + " " + change + " · " + language.text("峰值") + " " + highest
        }
        return TrendChartSummary(detail: detail,
                                 help: ([detail] + notes + (peak.map { [sampleTime($0.date)] } ?? [])).joined(separator: " · ")) {
            used(report)
        }
    }

    private func used(_ report: VolumeCapacityReport) -> some View {
        HStack(spacing: zoom.points(5)) {
            if let name = diskMenu?.selectedDisk?.name {
                Text(verbatim: name).font(zoom.caption2).truncationMode(.middle).help(name)
            }
            Text(language.text("已用")).font(zoom.caption2).foregroundStyle(.secondary).fixedSize()
            Text(report.latestOccupiedBytes.map(language.bytes) ?? "—")
                .font(zoom.subheadline.monospacedDigit().weight(.semibold))
                .layoutPriority(1)
        }
        .lineLimit(1)
    }

    private func sampleTime(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                                       time: .standard, locale: language.locale))
    }
}

struct VolumeChangeHighlight: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    var diskName: String?

    var body: some View {
        let volume = VolumeDisplayRow.rows(for: report, includesAvailable: false)
            .max { ($0.change?.magnitude ?? 0) < ($1.change?.magnitude ?? 0) }
        HStack(spacing: zoom.points(6)) {
            Text(language.text(volume == nil ? "已用空间变化" : "变化最大的卷") + (diskName.map { " · " + $0 } ?? ""))
                .foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: zoom.points(4))
            if let volume, let change = volume.change, change != 0 {
                Text(language.text(volume.name)).lineLimit(1)
                Text(language.signedBytes(change)).monospacedDigit()
                    .foregroundStyle(MetricView.changeTint(change))
            } else if volume == nil, let change = report.occupiedChange {
                Text(language.signedBytes(change)).monospacedDigit().foregroundStyle(MetricView.changeTint(change))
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

/// Splits a curve where it crosses the level it started from.
enum BaselineCurve {
    /// Keys are 1 above the baseline, -1 below it and 0 along it. `y` grows downwards.
    static func paths(_ points: [CGPoint], baseline: CGFloat) -> [Int64: Path] {
        var paths: [Int64: Path] = [:]
        func sign(_ y: CGFloat) -> Int64 { y == baseline ? 0 : y < baseline ? 1 : -1 }
        func add(_ start: CGPoint, _ end: CGPoint, _ side: Int64) {
            var path = paths[side] ?? Path()
            if path.currentPoint != start { path.move(to: start) }
            path.addLine(to: end)
            paths[side] = path
        }
        for (start, end) in zip(points, points.dropFirst()) {
            let from = sign(start.y), to = sign(end.y)
            if from * to < 0 {
                let share = (baseline - start.y) / (end.y - start.y)
                let crossing = CGPoint(x: start.x + (end.x - start.x) * share, y: baseline)
                add(start, crossing, from)
                add(crossing, end, to)
            } else {
                add(start, end, from == 0 ? to : from)
            }
        }
        return paths
    }
}

private struct VolumeUsagePlot<Summary: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    let history: VolumeHistoryModel
    let plotHeight: CGFloat
    let initialMB: Binding<Int>?
    @Binding var inspection: TrendInspection
    let presented: TimelineSelection?
    let awayUntil: Date?
    let diskMenu: DiskCurveMenu?
    @ViewBuilder var summary: () -> Summary
    private var viewport: TrendViewport { inspection.viewport }
    @State private var historicalTrend: VolumeCapacityTrend?

    var body: some View {
        let sampled = report.latest.date
        let end = max(sampled, awayUntil ?? sampled)
        let live = min(report.from + end.timeIntervalSince(sampled), end - 1)...end
        let earliest = history.historyStart ?? live.lowerBound
        let recorded = VolumeCapacityTrend(range: live, segments: report.segments, complete: report.complete)
        let liveTrend = awayUntil == nil ? recorded : recorded.showing(live)
        let limits = inspection.limits(live: live, earliest: earliest)
        let window = viewport.window(live: limits, earliest: limits.lowerBound)
        // Start the next read while the current buffer still spans the viewport.
        let request = window.map {
            VolumeCapacityTrend.bufferedRange(around: $0, within: limits)
        }
        let source = historicalTrend ?? liveTrend
        let displayed = window.map { source.showing($0) } ?? liveTrend
        let loading = window.map { !source.covers($0) } ?? false
        let values = displayed.segments.joined().lazy.map(\.occupiedBytes)
        let minimum = values.min() ?? 0
        let maximum = values.max() ?? 0
        let scale = VolumeUsageScale(minimum: minimum, maximum: maximum)
        TrendChartFrame(inspection: $inspection, live: live, earliest: earliest, height: plotHeight,
                        values: Double(minimum)...Double(maximum), kind: .disk,
                        initialMB: initialMB, diskMenu: diskMenu, summary: summary) { axis in
            chart(displayed, isLoading: loading, scale: scale, axis: axis, limits: limits)
        }
        .task(id: request) {
            guard let request else {
                historicalTrend = nil
                return
            }
            guard let result = await history.trend(in: request, stored: awayUntil != nil), !Task.isCancelled else { return }
            historicalTrend = result
        }
    }

    private func chart(_ trend: VolumeCapacityTrend, isLoading: Bool, scale: VolumeUsageScale, axis: TrendAxis?, limits: ClosedRange<Date>) -> some View {
        let range = trend.range
        let detail = isLoading ? language.text("正在载入历史")
            : trend.segments.isEmpty ? language.text("此时段无样本")
            : trend.complete ? nil : language.text("部分区间无样本")
        return TrendPlotArea(domain: range, axis: axis, historical: viewport.historical != nil, detail: detail) { size, time in
            let step = TrendSampling.interval(span: time.duration, width: size.width)
            let segments = trend.segments.map { segment in
                TrendSampling.reduce(segment, seconds: step,
                                     time: { Int($0.date.timeIntervalSince1970) }, value: { $0.occupiedBytes })
            }
            plot(trend, segments: segments, size: size, scale: scale, axis: axis, time: time, limits: limits)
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

    private func plot(_ trend: VolumeCapacityTrend, segments: [[VolumeChartPoint]], size: CGSize,
                      scale: VolumeUsageScale, axis: TrendAxis?, time: TrendTimeScale, limits: ClosedRange<Date>) -> some View {
        let inset = time.inset
        let vertical = axis == nil ? inset : zoom.points(TrendAxis.verticalInset)
        func height(_ bytes: Int64) -> CGFloat {
            let fraction = axis.map { ($0.upper - Double(bytes)) / $0.span } ?? scale.position(of: bytes)
            return vertical + max(0, size.height - 2 * vertical) * fraction
        }
        func position(_ point: VolumeChartPoint) -> CGPoint {
            CGPoint(x: time.x(point.date), y: height(point.occupiedBytes))
        }
        let initial = trend.segments.first?.first?.occupiedBytes ?? 0
        let baseline = height(initial)
        let curves = segments.map { $0.map(position) }
        return Canvas { context, canvas in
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
                                 with: .color(MetricView.changeTint(origin.y == baseline ? 0 : origin.y < baseline ? 1 : -1)))
                    continue
                }
                var area = Path()
                area.addLines([CGPoint(x: origin.x, y: baseline)] + positions
                              + [CGPoint(x: positions[positions.count - 1].x, y: baseline)])
                area.closeSubpath()
                for sign in [Int64(-1), 1] {
                    context.drawLayer { layer in
                        layer.clip(to: Path(CGRect(x: 0, y: sign > 0 ? min(0, baseline) : baseline, width: canvas.width,
                                                   height: max(0, sign > 0 ? baseline : canvas.height - baseline))))
                        layer.fill(area, with: .color(MetricView.changeTint(sign).opacity(0.18)))
                    }
                }
                let paths = BaselineCurve.paths(positions, baseline: baseline)
                for sign in [Int64(0), -1, 1] {
                    guard let path = paths[sign] else { continue }
                    context.stroke(path, with: .color(MetricView.changeTint(sign)),
                                   style: StrokeStyle(lineWidth: zoom.points(1.4), lineJoin: .round))
                }
            }
        }
        .modifier(TrendPlotInteraction(inspection: $inspection, source: .disk, scale: time, limits: limits,
                                       presented: presented, sample: trend.observation, sampleDate: \.date) { selected in
            let marker = position(selected)
            ZStack(alignment: .topLeading) {
                Path(ellipseIn: CGRect(x: marker.x - 2.5, y: marker.y - 2.5, width: 5, height: 5))
                    .fill(MetricView.changeTint(selected.occupiedBytes - initial))
                TrendPointLabel(text: self.time(selected.date, in: trend.range) + " · " + language.bytes(selected.occupiedBytes),
                                point: marker, curves: curves)
            }
        })
    }
}
