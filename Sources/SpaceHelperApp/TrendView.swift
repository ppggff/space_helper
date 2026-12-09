import SwiftUI
import SpaceHelperCore

enum TrendSeriesSelection: Hashable {
    case both, files, disk
}

// Both series use bytes relative to the start of the displayed interval.
// For the disk, used space grows when the available byte count falls.
struct DiskTrendSeries {
    struct Point: Equatable {
        let observed: VolumeChartPoint
        let change: Int64
    }

    let segments: [[Point]]
    var points: [Point] { segments.flatMap { $0 } }

    init(report: VolumeCapacityReport, from: Date, through: Date) {
        let clipped = report.segments.map { $0.filter { $0.date >= from && $0.date <= through } }
        guard let firstSegment = clipped.firstIndex(where: { !$0.isEmpty }),
              let first = clipped[firstSegment].first else {
            segments = []
            return
        }
        let reference: Int64
        if from <= report.from, let delta = report.availableChange {
            reference = report.latest.available - delta
        } else {
            // In an overlaid session the directory plot can start later.
            // Use a preceding sample only if it belongs to this same run.
            let before = report.segments[firstSegment].last { $0.date < from }
            if let before, from.timeIntervalSince(before.date) <= 90 {
                reference = before.available
            } else {
                reference = first.available
            }
        }
        segments = clipped.filter { !$0.isEmpty }.map { segment in
            segment.map { Point(observed: $0, change: reference - $0.available) }
        }
    }
}

struct TrendView: View {
    @Environment(\.interfaceLanguage) private var language
    let trend: ActivityTrend?
    let volume: VolumeCapacityReport?
    @State private var hoverX: CGFloat?

    private var diskColor: Color { .blue.opacity(0.46) }

    var body: some View {
        if let from = trend?.from ?? volume?.from,
           let through = [trend?.through, volume?.latest.date].compactMap({ $0 }).max() {
            let disk = volume.map { DiskTrendSeries(report: $0, from: from, through: through) }
            VStack(spacing: 2) {
                GeometryReader { geometry in
                    plot(from: from, through: through, disk: disk, size: geometry.size)
                }
                HStack(spacing: 4) {
                    Text(time(from, from: from, through: through))
                    Spacer(minLength: 2)
                    if let trend, trend.resolution > 1 {
                        Text(trend.resolution == 60 ? language.text("按分钟") : language.text("按小时"))
                    }
                    if let volume, !volume.complete {
                        Text(language.text("部分区间无样本"))
                    }
                    Spacer(minLength: 2)
                    Text(time(through, from: from, through: through))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary(from: from, through: through, disk: disk))
            .accessibilityIdentifier("changes-trend-plot")
        } else {
            Text(language.text("此时段暂无净变化"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func accessibilitySummary(from: Date, through: Date, disk: DiskTrendSeries?) -> String {
        var summaries: [String] = []
        if let trend, let latest = trend.points.last {
            summaries.append(language.text("净变化趋势，\(trend.points.count) 条变化，\(time(latest.date, from: from, through: through))，\(language.signedBytes(latest.deltaBytes))"))
        }
        if let latest = disk?.points.last {
            summaries.append(language.text("磁盘占用变化 \(language.signedBytes(latest.change))"))
        }
        return summaries.joined(separator: " · ")
    }

    private func plot(from: Date, through: Date, disk: DiskTrendSeries?, size: CGSize) -> some View {
        let inset: CGFloat = 4
        let plotWidth = max(0, size.width - 2 * inset)
        let plotHeight = max(0, size.height - 2 * inset)
        let duration = max(1, through.timeIntervalSince(from))
        let filePoints = trend?.points ?? []
        let values = filePoints.map(\.netBytes) + (disk?.points.map(\.change) ?? [])
        let minimum = Double(min(0, values.min() ?? 0))
        let maximum = Double(max(0, values.max() ?? 0))
        let span = max(1, maximum - minimum)
        func x(_ date: Date) -> CGFloat {
            inset + plotWidth * min(1, max(0, date.timeIntervalSince(from) / duration))
        }
        func y(_ value: Int64) -> CGFloat {
            inset + plotHeight * (maximum == minimum ? 0.5 : (maximum - Double(value)) / span)
        }
        let selectedFile = hoverX.flatMap { hover in
            filePoints.min { abs(x($0.date) - hover) < abs(x($1.date) - hover) }
        } ?? (volume == nil && filePoints.count == 1 ? filePoints.first : nil)
        let selectedDisk = hoverX.flatMap { hover in
            // Avoid snapping the marker across an unobserved gap.
            disk?.segments.first { segment in
                guard let low = segment.first, let high = segment.last else { return false }
                return hover >= x(low.observed.date) - 3 && hover <= x(high.observed.date) + 3
            }?.min { abs(x($0.observed.date) - hover) < abs(x($1.observed.date) - hover) }
        }
        return ZStack(alignment: .topLeading) {
            if let trend {
                ForEach(trend.gaps.indices, id: \.self) { index in
                    let gap = trend.gaps[index]
                    Rectangle().fill(.secondary.opacity(0.12))
                        .frame(width: x(gap.upperBound) - x(gap.lowerBound), height: size.height)
                        .offset(x: x(gap.lowerBound))
                }
            }
            Path { path in
                path.move(to: CGPoint(x: inset, y: y(0)))
                path.addLine(to: CGPoint(x: inset + plotWidth, y: y(0)))
            }
            .stroke(.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            Canvas { context, _ in
                for segment in disk?.segments ?? [] {
                    guard let first = segment.first else { continue }
                    let origin = CGPoint(x: x(first.observed.date), y: y(first.change))
                    if segment.count == 1 {
                        context.fill(Path(ellipseIn: CGRect(x: origin.x - 2, y: origin.y - 2, width: 4, height: 4)),
                                     with: .color(diskColor))
                    } else {
                        let path = Path { path in
                            path.move(to: origin)
                            for point in segment.dropFirst() {
                                path.addLine(to: CGPoint(x: x(point.observed.date), y: y(point.change)))
                            }
                        }
                        context.stroke(path, with: .color(diskColor), style: StrokeStyle(lineWidth: 1.25, lineJoin: .round))
                    }
                }
                if let trend {
                    let paths = Self.stepPaths(filePoints, from: x(trend.from), through: x(trend.through), x: x, y: y)
                    for sign in [Int64(0), -1, 1] {
                        guard let path = paths[sign] else { continue }
                        context.stroke(path, with: .color(MetricView.changeTint(sign)),
                                       style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
                    }
                }
            }
            if let selectedDisk {
                Circle().fill(diskColor).frame(width: 5, height: 5)
                    .position(x: x(selectedDisk.observed.date), y: y(selectedDisk.change))
            }
            if let selectedFile {
                Circle().fill(MetricView.changeTint(selectedFile.deltaBytes))
                    .frame(width: 6, height: 6)
                    .position(x: x(selectedFile.date), y: y(selectedFile.netBytes))
            }
            if selectedDisk != nil || selectedFile != nil {
                VStack(alignment: .leading, spacing: 1) {
                    if let selectedFile {
                        let label = volume == nil ? "" : language.text("文件") + " "
                        let amount = volume == nil ? selectedFile.deltaBytes : selectedFile.netBytes
                        Text(label + time(selectedFile.date, from: from, through: through)
                             + " · " + language.signedBytes(amount))
                    }
                    if let selectedDisk {
                        Text(language.text("磁盘") + " " + time(selectedDisk.observed.date, from: from, through: through)
                             + " · " + language.signedBytes(selectedDisk.change))
                    }
                }
                .font(.caption2.monospacedDigit().weight(.medium))
                .padding(.horizontal, 4).padding(.vertical, 2)
                .background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 3))
                .padding(.leading, 4)
                .frame(maxHeight: .infinity, alignment: (selectedFile?.netBytes ?? selectedDisk?.change ?? 0) >= 0
                       ? .bottomLeading : .topLeading)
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

    private func time(_ date: Date, from: Date, through: Date) -> String {
        let showDate = !Calendar.current.isDate(from, inSameDayAs: through)
        let detailed = trend.map { $0.resolution == 1 } ?? (through.timeIntervalSince(from) <= 60)
        return date.formatted(Date.FormatStyle(date: showDate ? .abbreviated : .omitted,
                                               time: detailed ? .standard : .shortened,
                                               locale: language.locale))
    }
}
