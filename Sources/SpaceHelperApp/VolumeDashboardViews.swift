import SwiftUI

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
    let indexedBytes: Int64?
    let indexedChange: () -> Int64?
    let browseDirectories: (() -> Void)?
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
        VStack(alignment: .leading, spacing: 5) {
            if let indexedBytes {
                Text(language.text("根目录索引（去重估算） \(language.bytes(indexedBytes))"))
            }
            if report.complete, let indexedChange = indexedChange(),
               let delta = report.usedChanges[VolumeCapacitySample.dataMount] {
                Text(language.text("卷与目录变化差额（估算）") + " " + language.signedBytes(delta - indexedChange))
            }
            if let browseDirectories {
                Button(language.text("查看已索引目录"), action: browseDirectories)
                    .buttonStyle(PanelLinkStyle())
            }
            Text(language.text("系统保护路径的占用计入卷统计。"))
                .foregroundStyle(.secondary)
        }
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
struct VolumeAvailabilitySection: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    let history: VolumeHistoryModel
    let plotHeight: CGFloat

    var body: some View {
        let points = report.segments.joined()
        let low = points.min { $0.available < $1.available }
        let delta = report.availableChange
        VStack(alignment: .leading, spacing: 4) {
            VolumeAvailabilityPlot(report: report, history: history, plotHeight: plotHeight) {
                HStack(alignment: .top, spacing: 5) {
                    metric(language.text("磁盘可用空间"), value: language.bytes(report.latest.available))
                    metric(language.text("可用空间变化"), value: delta.map { $0 == 0 ? language.bytes(0) : language.signedBytes($0) } ?? "—",
                           tint: delta.map { MetricView.changeTint(-$0) } ?? .secondary)
                    metric(language.text("最低可用"), value: low.map { language.bytes($0.available) } ?? "—",
                           note: low.map { sampleTime($0.date) })
                }
            }
            if let volume = VolumeDisplayRow.rows(for: report, includesAvailable: false)
                .max(by: { ($0.change?.magnitude ?? 0) < ($1.change?.magnitude ?? 0) }),
               let change = volume.change, change != 0 {
                HStack(spacing: 6) {
                    Text(language.text("变化最大的卷")).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(language.text(volume.name)).lineLimit(1)
                    Text(language.signedBytes(change)).monospacedDigit()
                        .foregroundStyle(MetricView.changeTint(change))
                }
                .font(.caption2)
            }
        }
    }

    private func metric(_ title: String, value: String, tint: Color = .primary, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                if let note {
                    HStack(spacing: 3) {
                        Text(value).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(tint)
                        Text(note).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
                Text(value).font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(tint).minimumScaleFactor(0.8)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(([title, value] + (note.map { [$0] } ?? [])).joined(separator: " · "))
    }

    private func sampleTime(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                                       time: .shortened, locale: language.locale))
    }
}

struct VolumeAvailabilityScale {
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

private struct VolumeAvailabilityPlot<Summary: View>: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    let history: VolumeHistoryModel
    let plotHeight: CGFloat
    @ViewBuilder var summary: () -> Summary
    @State private var hover: CGFloat?
    @State private var viewport = TrendViewport()
    @State private var historicalTrend: VolumeCapacityTrend?
    private let axisWidth: CGFloat = 50
    private let axisGap: CGFloat = 4
    private let verticalInset: CGFloat = 7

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
        VStack(spacing: 2) {
            HStack(alignment: .top, spacing: 6) {
                summary()
                TrendNavigation(viewport: $viewport, live: live, earliest: earliest)
            }
            chart(range: displayed.range, segments: displayed.segments, complete: displayed.complete,
                  isLoading: request != nil)
                .modifier(TrendChartInteraction(viewport: $viewport, live: live, earliest: earliest,
                                                leadingInset: axisWidth + axisGap + 4))
                .frame(height: plotHeight)
        }
        .onChange(of: window, initial: true) { updateDisplayedTrend(for: window) }
        .task(id: request) {
            guard let request else { return }
            guard let result = await history.trend(in: request), !Task.isCancelled else { return }
            historicalTrend = result
            updateDisplayedTrend(for: viewport.window(live: live, earliest: earliest))
        }
    }

    @State private var displayedTrend: VolumeCapacityTrend?

    private func updateDisplayedTrend(for window: ClosedRange<Date>?) {
        if let window, let historicalTrend, historicalTrend.covers(window) {
            displayedTrend = historicalTrend.showing(window)
        } else if window == nil {
            displayedTrend = nil
        }
    }

    private func chart(range: ClosedRange<Date>, segments: [[VolumeChartPoint]], complete: Bool, isLoading: Bool) -> some View {
        let points = segments.joined()
        let minimum = points.map(\.available).min() ?? report.latest.available
        let maximum = points.map(\.available).max() ?? minimum
        let scale = VolumeAvailabilityScale(minimum: minimum, maximum: maximum)
        return VStack(spacing: 2) {
            GeometryReader { geometry in
                let width = max(0, geometry.size.width - axisWidth - axisGap)
                HStack(spacing: axisGap) {
                    axis(scale: scale, height: geometry.size.height)
                        .frame(width: axisWidth, height: geometry.size.height)
                    plot(scale: scale, size: CGSize(width: width, height: geometry.size.height), range: range, segments: segments)
                }
            }
            HStack {
                Text(time(range.lowerBound, in: range))
                Spacer()
                if isLoading { Text(language.text("正在载入历史")) }
                else if !isLoading && segments.isEmpty { Text(language.text("此时段无样本")) }
                else if !isLoading && !complete { Text(language.text("部分区间无样本")) }
                Spacer()
                Text(time(range.upperBound, in: range))
            }
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.leading, axisWidth + axisGap + 4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(language.text("磁盘可用空间趋势"))
        .accessibilityValue(points.last.map { language.bytes($0.available) } ?? language.text("此时段无样本"))
        .accessibilityIdentifier("disk-availability-trend")
    }

    private func time(_ date: Date, in range: ClosedRange<Date>) -> String {
        let showDate = !Calendar.current.isDate(range.lowerBound, inSameDayAs: range.upperBound)
            || (viewport.historical != nil && !Calendar.current.isDateInToday(date))
        let detailed = range.upperBound.timeIntervalSince(range.lowerBound) <= 120
        return date.formatted(Date.FormatStyle(date: showDate ? .abbreviated : .omitted,
                                               time: detailed ? .standard : .shortened, locale: language.locale))
    }

    private func ordinate(_ fraction: Double, height: CGFloat) -> CGFloat {
        verticalInset + max(0, height - 2 * verticalInset) * fraction
    }

    private func axis(scale: VolumeAvailabilityScale, height: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach([0.0, 0.5, 1.0], id: \.self) { level in
                let value = scale.upper - (scale.upper - scale.lower) * level
                Text(language.bytes(Int64(exactly: value) ?? .max))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(width: axisWidth, alignment: .trailing)
                    .position(x: axisWidth / 2, y: ordinate(level, height: height))
            }
        }
        .accessibilityHidden(true)
    }

    private func plot(scale: VolumeAvailabilityScale, size: CGSize, range: ClosedRange<Date>,
                      segments: [[VolumeChartPoint]]) -> some View {
        let duration = max(1, range.upperBound.timeIntervalSince(range.lowerBound))
        func position(_ point: VolumeChartPoint) -> CGPoint {
            let x = max(0, size.width - 8) * min(1, max(0, point.date.timeIntervalSince(range.lowerBound) / duration))
            return CGPoint(x: 4 + x, y: ordinate(scale.position(of: point.available), height: size.height))
        }
        let selected = hover.flatMap { hover in
            segments.first { segment in
                guard let first = segment.first, let last = segment.last else { return false }
                return hover >= position(first).x - 3 && hover <= position(last).x + 3
            }?.min { abs(position($0).x - hover) < abs(position($1).x - hover) }
        }
        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                let guides = Path { path in
                    for level in [0.0, 0.5, 1.0] {
                        let y = ordinate(level, height: size.height)
                        path.move(to: CGPoint(x: 4, y: y))
                        path.addLine(to: CGPoint(x: max(4, size.width - 4), y: y))
                    }
                }
                context.stroke(guides, with: .color(.secondary.opacity(0.23)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                for segment in segments {
                    guard let first = segment.first else { continue }
                    let origin = position(first)
                    if segment.count == 1 {
                        context.fill(Path(ellipseIn: CGRect(x: origin.x - 2, y: origin.y - 2, width: 4, height: 4)),
                                     with: .color(.blue))
                    } else {
                        let line = Path { path in
                            path.move(to: origin)
                            for point in segment.dropFirst() { path.addLine(to: position(point)) }
                        }
                        context.stroke(line, with: .color(.blue), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
                    }
                }
            }
            if let selected {
                Circle().fill(.blue).frame(width: 5, height: 5).position(position(selected))
                Text(time(selected.date, in: range) + " · " + language.bytes(selected.available))
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 4)
                    .background(.background, in: RoundedRectangle(cornerRadius: 3))
                    .frame(maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): hover = location.x
            case .ended: hover = nil
            }
        }
    }
}
