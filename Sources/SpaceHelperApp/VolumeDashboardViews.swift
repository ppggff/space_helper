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
    let indexedChange: Int64?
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
            if report.complete, let indexedChange,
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
    let plotHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(language.text("磁盘可用空间")).font(.caption.weight(.medium))
                Spacer(minLength: 4)
                Text(language.bytes(report.latest.available)).font(.caption.monospacedDigit())
                if let delta = report.availableChange, delta != 0 {
                    Text(language.signedBytes(delta))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(MetricView.changeTint(-delta))
                }
            }
            VolumeAvailabilityPlot(report: report)
                .frame(height: plotHeight)
        }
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

private struct VolumeAvailabilityPlot: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    @State private var hover: CGFloat?

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { geometry in
                plot(size: geometry.size)
            }
            HStack {
                Text(time(report.from))
                Spacer()
                if !report.complete { Text(language.text("部分区间无样本")) }
                Spacer()
                Text(time(report.latest.date))
            }
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(language.text("磁盘可用空间趋势"))
        .accessibilityValue(language.bytes(report.latest.available))
        .accessibilityIdentifier("disk-availability-trend")
    }

    private func time(_ date: Date) -> String {
        let showDate = !Calendar.current.isDate(report.from, inSameDayAs: report.latest.date)
        return date.formatted(Date.FormatStyle(date: showDate ? .abbreviated : .omitted,
                                               time: .shortened, locale: language.locale))
    }

    private func plot(size: CGSize) -> some View {
        let points = report.segments.flatMap { $0 }
        let minimum = points.map(\.available).min() ?? report.latest.available
        let maximum = points.map(\.available).max() ?? minimum
        let scale = VolumeAvailabilityScale(minimum: minimum, maximum: maximum)
        let duration = max(1, report.latest.date.timeIntervalSince(report.from))
        func position(_ point: VolumeChartPoint) -> CGPoint {
            let x = max(0, size.width - 8) * min(1, max(0, point.date.timeIntervalSince(report.from) / duration))
            return CGPoint(x: 4 + x, y: 4 + max(0, size.height - 8) * scale.position(of: point.available))
        }
        let selected = hover.flatMap { hover in
            report.segments.first { segment in
                guard let first = segment.first, let last = segment.last else { return false }
                return hover >= position(first).x - 3 && hover <= position(last).x + 3
            }?.min { abs(position($0).x - hover) < abs(position($1).x - hover) }
        }
        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                for segment in report.segments {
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
                Text(time(selected.date) + " · " + language.bytes(selected.available))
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
