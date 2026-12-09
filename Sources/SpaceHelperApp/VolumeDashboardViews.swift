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
                                .help(language.text(row.name) + " · " + language.bytes(row.bytes))
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .frame(height: 12)
                .accessibilityHidden(true)

                ForEach(rows) { row in
                    if row.id == VolumeCapacitySample.dataMount {
                        DisclosureGroup(isExpanded: $expandsData) {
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
                            .padding(.top, 4)
                        } label: {
                            rowLabel(row)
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

    private func rowLabel(_ row: VolumeDisplayRow) -> some View {
        HStack(spacing: 6) {
            Circle().fill(row.color.opacity(0.68)).frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(language.text(row.name)).lineLimit(1)
            Spacer(minLength: 4)
            Text(language.bytes(row.bytes)).monospacedDigit().lineLimit(1)
        }
    }
}

struct VolumeChangesSection: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport
    let indexedChange: Int64?
    let showsDifference: Bool
    @State var isExpanded: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(VolumeDisplayRow.rows(for: report, includesAvailable: false)) { row in
                    values(language.text(row.name), bytes: row.bytes, change: row.change)
                }
                if let indexedChange {
                    values(language.text("目录历史已记录"), bytes: nil, change: indexedChange)
                    if showsDifference, report.complete, let dataChange = report.usedChanges[VolumeCapacitySample.dataMount] {
                        let difference = dataChange - indexedChange
                        if difference != 0 {
                            values(language.text("卷与目录变化差额（估算）"), bytes: nil, change: difference)
                                .help(language.text("卷和目录的计量口径不同。差额可能包括未覆盖路径、共享块和文件系统开销。"))
                        }
                    }
                }
                if !report.complete {
                    Text(language.text("卷历史未覆盖完整区间"))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 6)
        } label: {
            HStack {
                Text(language.text("卷占用与变化")).fontWeight(.medium)
                Spacer(minLength: 4)
                if let dataChange = report.usedChanges[VolumeCapacitySample.dataMount] {
                    Text(language.text("Data \(language.signedBytes(dataChange))"))
                        .foregroundStyle(MetricView.changeTint(dataChange))
                        .monospacedDigit()
                }
            }
        }
        .font(.caption)
        .padding(.vertical, 5)
        .padding(.horizontal, 3)
    }

    private func values(_ name: String, bytes: Int64?, change: Int64?) -> some View {
        HStack(spacing: 8) {
            Text(name).lineLimit(1)
            Spacer(minLength: 4)
            if let bytes { Text(language.bytes(bytes)).foregroundStyle(.secondary) }
            Text(change.map(language.signedBytes) ?? "—")
                .foregroundStyle(change.map(MetricView.changeTint) ?? .secondary)
                .frame(minWidth: 65, alignment: .trailing)
        }
        .monospacedDigit()
    }
}

struct VolumeAvailabilitySection: View {
    @Environment(\.interfaceLanguage) private var language
    let report: VolumeCapacityReport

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
                .frame(height: 62)
        }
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
        let span = Double(max(1, maximum - minimum))
        let duration = max(1, report.latest.date.timeIntervalSince(report.from))
        func position(_ point: VolumeChartPoint) -> CGPoint {
            let x = max(0, size.width - 8) * min(1, max(0, point.date.timeIntervalSince(report.from) / duration))
            let level = maximum == minimum ? 0.5 : Double(maximum - point.available) / span
            return CGPoint(x: 4 + x, y: 4 + max(0, size.height - 8) * level)
        }
        let selected = hover.flatMap { hover in
            points.min { abs(position($0).x - hover) < abs(position($1).x - hover) }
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
