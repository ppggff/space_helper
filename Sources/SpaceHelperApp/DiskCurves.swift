import SwiftUI
import SpaceHelperCore

/// The disk that the capacity chart shows.
enum DiskCurveChoice: Hashable {
    /// The one that holds the open folder.
    case own
    case disk(String)
    case all

    /// The chosen disk can belong to a folder that was open before.
    func available(in disks: [DiskReading]) -> Self {
        switch self {
        case .own: .own
        case .disk(let id): disks.dropFirst().contains { $0.id == id } ? self : .own
        case .all: disks.count > 1 ? .all : .own
        }
    }
}

/// The capacity of one disk in the chart of all disks. Each has a scale of its own around the common zero line.
struct DiskCurve: Equatable, Identifiable {
    /// Smaller changes do not fill the height of the chart.
    static let smallestRange = 1_000_000_000.0
    let id: String
    let name: String
    let colorIndex: Int
    let trend: VolumeCapacityTrend
    let capacity: Int64?
    enum State { case ready, loading, failed }
    var state: State = .ready

    /// Keep showing samples while a pan or a new disk triggers another read.
    @MainActor static func showing(_ disk: DiskReading, index: Int, report: VolumeCapacityReport?,
                                   domain: ClosedRange<Date>, historical: VolumeCapacityTrend?, state: State) -> Self {
        let live = VolumeCapacityTrend(range: domain, segments: report?.segments ?? [], complete: report?.complete ?? false)
        let trend = (historical ?? live).showing(domain)
        return Self(id: disk.id, name: disk.name, colorIndex: index, trend: trend, capacity: report?.latest.capacity, state: state)
    }

    var start: VolumeChartPoint? { trend.segments.first?.first }
    var end: VolumeChartPoint? { trend.segments.last?.last }
    var range: Double {
        guard let start else { return Self.smallestRange }
        return trend.segments.joined().reduce(Self.smallestRange) { max($0, abs(Double($1.occupiedBytes - start.occupiedBytes))) }
    }
    /// Nil without two samples.
    var change: Int64? {
        guard let start, let end, start.date < end.date else { return nil }
        return end.occupiedBytes - start.occupiedBytes
    }

    func available(at point: VolumeChartPoint) -> Int64? { point.availableBytes ?? capacity.map { max(0, $0 - point.occupiedBytes) } }

    /// From -1 to 1. Zero is the usage at the start, and more usage is above it.
    func height(of point: VolumeChartPoint, scale: Double? = nil) -> Double {
        start.map { Double(point.occupiedBytes - $0.occupiedBytes) / (scale ?? range) } ?? 0
    }

    /// The time up to now that the interval covers. A disk that is away has no newer samples.
    static func window(_ reports: [VolumeCapacityReport]) -> ClosedRange<Date>? {
        guard let latest = reports.max(by: { $0.latest.date < $1.latest.date }) else { return nil }
        return min(latest.from, latest.latest.date - 1)...latest.latest.date
    }
}

/// Follows the capacity of all listed disks.
struct DiskReports<Content: View>: View {
    let disks: [DiskReading]
    let interval: ChangeInterval
    /// Set while a time in the past is selected.
    var selected: [String: VolumeCapacityReport]?
    @ViewBuilder let content: (@escaping (DiskReading) -> VolumeCapacityReport?) -> Content
    @State private var revision = 0

    var body: some View {
        let _ = revision
        content { disk in
            if let selected { return selected[disk.id] }
            return disk.history.reports[interval]
        }
        .modifier(DiskUpdates(disks: disks, revision: $revision))
        .task(id: disks.filter(\.isAway).map(\.historyKey)) {
            for disk in disks where disk.isAway && disk.history.reports.isEmpty { await disk.history.loadStored() }
        }
    }
}

struct DiskGroupHeading: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let disk: DiskReading
    let report: VolumeCapacityReport?
    var isSelection = false

    var body: some View {
        HStack(spacing: zoom.points(6)) {
            Text(verbatim: disk.name).font(zoom.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if !isSelection, let note { Text(verbatim: note).font(zoom.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .help(disk.path)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("disk-group")
    }

    private var note: String? {
        if disk.isAway {
            return Self.awayText(report, language)
        }
        return disk.status(in: language)
    }

    static func awayText(_ report: VolumeCapacityReport?, _ language: InterfaceLanguage) -> String {
        report.map { language.text("未连接") + " · " + language.text("最后读数 \(time($0.latest.date, language))") } ?? language.text("未连接")
    }

    private static func time(_ date: Date, _ language: InterfaceLanguage) -> String {
        date.formatted(Date.FormatStyle(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                                        time: .shortened, locale: language.locale))
    }
}

/// A compact menu in the chart toolbar. The selection only changes the plot.
struct DiskCurveMenu: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let disks: [DiskReading]
    @Binding var choice: DiskCurveChoice

    var selectedDisk: DiskReading? {
        switch choice.available(in: disks) {
        case .own: disks.first
        case .disk(let id): disks.first { $0.id == id }
        case .all: nil
        }
    }

    var body: some View {
        let title = language.text("曲线显示的磁盘")
        let current = selectedDisk?.name ?? language.text("全部")
        Menu {
            Picker(title, selection: Binding(get: { choice.available(in: disks) }, set: { choice = $0 })) {
                ForEach(Array(disks.enumerated()), id: \.element.id) { index, disk in
                    Text(verbatim: disk.name).tag(index == 0 ? DiskCurveChoice.own : .disk(disk.id))
                }
                Divider()
                Text(language.text("全部")).tag(DiskCurveChoice.all)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: selectedDisk == nil ? "square.stack.3d.up" : "externaldrive")
                .font(zoom.caption2)
                .frame(width: zoom.points(18), height: zoom.points(14))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.borderless)
        .controlSize(zoom.smallControl)
        .fixedSize()
        .accessibilityIdentifier("disk-curve")
        .accessibilityLabel(title)
        .accessibilityValue(Text(verbatim: current))
        .help(title + " · " + current)
    }
}

/// The capacity of one disk, or of all of them, over time.
struct DiskCapacityChart: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let disks: [DiskReading]
    let interval: ChangeInterval
    let plotHeight: CGFloat
    let initialMB: Binding<Int>?
    @Binding var choice: DiskCurveChoice
    @Binding var inspection: TrendInspection
    let presented: TimelineSelection?
    let selectedReports: [String: VolumeCapacityReport]

    private var diskMenu: DiskCurveMenu? {
        disks.count > 1 ? DiskCurveMenu(disks: disks, choice: $choice) : nil
    }

    var body: some View {
        let shown = choice.available(in: disks)
        DiskReports(disks: disks, interval: interval) { report in
            switch shown {
            case .all: allDisks(report)
            case .own: if let disk = disks.first { single(disk, report) }
            case .disk(let id): if let disk = disks.first(where: { $0.id == id }) { single(disk, report) }
            }
        }
    }

    @ViewBuilder private func single(_ disk: DiskReading, _ report: (DiskReading) -> VolumeCapacityReport?) -> some View {
        if let live = report(disk) {
            let now = disk.isAway ? DiskCurve.window(disks.compactMap(report))?.upperBound : nil
            VolumeUsageSection(liveReport: live, history: disk.history, plotHeight: plotHeight, initialMB: initialMB,
                               inspection: $inspection, presented: presented, selectedReport: selectedReports[disk.id],
                               awayUntil: now, diskMenu: diskMenu)
                .id(interval)
        } else {
            waiting
        }
    }

    @ViewBuilder private func allDisks(_ report: @escaping (DiskReading) -> VolumeCapacityReport?) -> some View {
        if let live = DiskCurve.window(disks.compactMap(report)) {
            AllDisksPlot(disks: disks, reports: Dictionary(uniqueKeysWithValues: disks.compactMap { disk in report(disk).map { (disk.id, $0) } }),
                         live: live, plotHeight: plotHeight, inspection: $inspection, presented: presented,
                         selectedReports: selectedReports, diskMenu: diskMenu)
                .id(interval)
        } else {
            waiting
        }
    }

    @ViewBuilder private var waiting: some View {
        HStack(spacing: zoom.points(6)) {
            Text(language.text("磁盘容量历史积累中")).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            diskMenu
            if inspection.selection != nil || inspection.viewport.historical != nil {
                TrendBackToLiveButton { inspection.reset() }
            }
        }
        .font(zoom.caption2)
    }
}

private struct AllDisksPlot: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let disks: [DiskReading]
    let reports: [String: VolumeCapacityReport]
    let live: ClosedRange<Date>
    let plotHeight: CGFloat
    @Binding var inspection: TrendInspection
    let presented: TimelineSelection?
    let selectedReports: [String: VolumeCapacityReport]
    let diskMenu: DiskCurveMenu?
    private struct Request: Equatable {
        let range: ClosedRange<Date>
        let disks: [String]
    }
    @State private var completed: Request?
    @State private var historical: [String: VolumeCapacityTrend] = [:]
    @State private var failed = Set<String>()

    // Red and green stand for growth and shrinkage elsewhere.
    private static let colors: [Color] = [.blue, .orange, .purple, .teal, .brown, .indigo]
    private static func color(_ index: Int) -> Color { colors[index % colors.count] }
    private static func dash(_ index: Int) -> [CGFloat] {
        switch (index / colors.count) % 3 {
        case 1: [6, 3]
        case 2: [2, 3]
        default: []
        }
    }

    private struct Sample: Equatable {
        struct Item: Equatable { let curve: Int, point: VolumeChartPoint }
        let date: Date
        let items: [Item]
    }

    var body: some View {
        let earliest = disks.compactMap(\.history.historyStart).min() ?? live.lowerBound
        let limits = inspection.limits(live: live, earliest: earliest)
        let window = inspection.viewport.window(live: limits, earliest: limits.lowerBound)
        let request = window.map {
            Request(range: VolumeCapacityTrend.bufferedRange(around: $0, within: limits), disks: disks.map(\.historyKey))
        }
        let domain = window ?? live
        let loading = request != nil && request != completed
        let curves = disks.enumerated().map { index, disk in
            let state: DiskCurve.State = loading ? .loading : request != nil && failed.contains(disk.id) ? .failed : .ready
            return DiskCurve.showing(disk, index: index, report: reports[disk.id], domain: domain,
                                     historical: request == nil ? nil : historical[disk.id], state: state)
        }
        TrendChartFrame(inspection: $inspection, live: live, earliest: earliest, height: plotHeight, values: 0...1, kind: .disk,
                        initialMB: nil, diskMenu: diskMenu, summary: { legend(curves) }) { _ in
            TrendPlotArea(domain: domain, axis: nil, historical: inspection.viewport.historical != nil,
                          detail: language.text(loading ? "正在载入历史" : "各盘刻度不同")) { size, time in
                plot(curves, size: size, time: time, limits: limits)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(language.text("各盘已用空间趋势"))
            .accessibilityValue(curves.map { curve in
                let free = curve.end.flatMap(curve.available).map { language.text("可用 \(language.bytes($0))") }
                return [curve.name, amount(curve.change), free].compactMap { $0 }.joined(separator: " ")
            }.joined(separator: language.text("、")))
            .accessibilityIdentifier("all-disks-trend")
        }
        .task(id: request) {
            guard let request else { completed = nil; historical = [:]; failed = []; return }
            var loaded = historical.filter { key, _ in disks.contains { $0.id == key } }
            var failures = Set<String>()
            for disk in disks {
                if let trend = await disk.history.trend(in: request.range, stored: disk.isAway) {
                    loaded[disk.id] = trend
                } else { failures.insert(disk.id) }
                guard !Task.isCancelled else { return }
            }
            historical = loaded
            failed = failures
            completed = request
        }
    }

    private func amount(_ change: Int64?) -> String {
        change.map { $0 == 0 ? language.bytes(0) : language.signedBytes($0) } ?? "—"
    }

    private func legend(_ curves: [DiskCurve]) -> some View {
        VStack(alignment: .leading, spacing: zoom.points(2)) {
            ForEach(Array(zip(disks, curves)), id: \.1.id) { disk, curve in
                let selected = presented == nil ? nil : selectedReports[disk.id]
                let change = presented == nil ? curve.change : selected?.occupiedChange
                let available = presented == nil ? curve.end.flatMap(curve.available) : selected?.latest.available
                HStack(spacing: zoom.points(5)) {
                    if curve.colorIndex < Self.colors.count {
                        Circle().fill(Self.color(curve.colorIndex)).frame(width: zoom.points(7), height: zoom.points(7))
                    } else {
                        Path { path in path.move(to: .zero); path.addLine(to: CGPoint(x: 18, y: 0)) }
                            .stroke(Self.color(curve.colorIndex), style: StrokeStyle(lineWidth: 2, dash: Self.dash(curve.colorIndex)))
                            .frame(width: 18, height: 1)
                    }
                    Text(verbatim: disk.name).lineLimit(1).truncationMode(.middle)
                    if curve.state == .failed {
                        Text(language.text("暂时无法读取所选时段")).foregroundStyle(.secondary)
                    } else if curve.state == .loading, curve.trend.segments.isEmpty {
                        Text(language.text("正在载入历史")).foregroundStyle(.secondary)
                    } else if curve.trend.segments.isEmpty, presented == nil {
                        Text(language.text(disk.isAway ? "未连接" : "此时段无样本")).foregroundStyle(.secondary).fixedSize()
                    } else {
                        Text(verbatim: amount(change)).foregroundStyle(MetricView.changeTint(change ?? 0)).fixedSize()
                        if let available {
                            Text(language.text("可用 \(language.bytes(available))")).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if disk.isAway, presented == nil { Text(language.text("未连接")).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
                .monospacedDigit()
                .accessibilityElement(children: .combine)
            }
        }
        .font(zoom.caption2)
        .accessibilityIdentifier("all-disks-legend")
    }

    private func plot(_ curves: [DiskCurve], size: CGSize, time: TrendTimeScale, limits: ClosedRange<Date>) -> some View {
        let middle = size.height / 2, reach = max(0, middle - zoom.points(6))
        // Calculate each scale once, not once for every plotted point.
        let ranges = curves.map(\.range)
        func position(_ point: VolumeChartPoint, _ curve: DiskCurve) -> CGPoint {
            CGPoint(x: time.x(point.date), y: middle - reach * curve.height(of: point, scale: ranges[curve.colorIndex]))
        }
        let step = TrendSampling.interval(span: time.duration, width: size.width)
        let lines = curves.map { curve in
            curve.trend.segments.map { segment in
                TrendSampling.reduce(segment, seconds: step, time: { Int($0.date.timeIntervalSince1970) }, value: { $0.occupiedBytes })
                    .map { position($0, curve) }
            }
        }
        func sample(_ date: Date, _ tolerance: TimeInterval) -> Sample? {
            let items = curves.enumerated().compactMap { index, curve in
                curve.trend.observation(at: date, tolerance: tolerance).map { Sample.Item(curve: index, point: $0) }
            }
            return items.min { abs($0.point.date.timeIntervalSince(date)) < abs($1.point.date.timeIntervalSince(date)) }
                .map { Sample(date: $0.point.date, items: items) }
        }
        return Canvas { context, _ in
            context.stroke(Path { path in
                path.move(to: CGPoint(x: time.inset, y: middle))
                path.addLine(to: CGPoint(x: max(time.inset, size.width - time.inset), y: middle))
            }, with: .color(.secondary.opacity(0.4)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            for (curve, segments) in zip(curves, lines) {
                let color = Self.color(curve.colorIndex)
                for points in segments {
                    if points.count == 1 {
                        context.fill(Path(ellipseIn: CGRect(x: points[0].x - 2, y: points[0].y - 2, width: 4, height: 4)), with: .color(color))
                    } else {
                        context.stroke(Path { $0.addLines(points) }, with: .color(color),
                                       style: StrokeStyle(lineWidth: zoom.points(1.4), lineJoin: .round, dash: Self.dash(curve.colorIndex)))
                    }
                }
            }
        }
        .modifier(TrendPlotInteraction(inspection: $inspection, source: .disk, scale: time, limits: limits,
                                       presented: presented, sample: sample, sampleDate: \.date) { selected in
            let marks = selected.items.map { position($0.point, curves[$0.curve]) }
            ZStack(alignment: .topLeading) {
                ForEach(Array(zip(selected.items, marks)), id: \.0.curve) { item, mark in
                    Path(ellipseIn: CGRect(x: mark.x - 2.5, y: mark.y - 2.5, width: 5, height: 5)).fill(Self.color(curves[item.curve].colorIndex))
                }
                TrendPointLabel(text: label(selected, curves, in: time.domain), point: marks.first ?? .zero, curves: lines.flatMap { $0 },
                                lines: selected.items.count + 1)
            }
        })
    }

    private func label(_ sample: Sample, _ curves: [DiskCurve], in range: ClosedRange<Date>) -> String {
        let time = TrendTimeAxis.label(sample.date, in: range, historical: inspection.viewport.historical != nil,
                                       precise: range.upperBound.timeIntervalSince(range.lowerBound) <= 120, language: language)
        return ([time] + sample.items.map { item in
            let curve = curves[item.curve]
            let change = curve.start.map { item.point.occupiedBytes - $0.occupiedBytes }
            let available = curve.available(at: item.point).map { " · " + language.text("可用 \(language.bytes($0))") } ?? ""
            return curve.name + " " + amount(change) + available
        }).joined(separator: "\n")
    }
}
