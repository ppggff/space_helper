import SwiftUI
import SpaceHelperCore

struct TrendView: View {
    @Environment(\.interfaceLanguage) private var language
    let trend: ActivityTrend?
    @State private var hoverX: CGFloat?

    var body: some View {
        if let trend, let latest = trend.points.last {
            VStack(spacing: 2) {
                GeometryReader { geometry in
                    plot(trend, size: geometry.size)
                }
                HStack(spacing: 4) {
                    Text(time(trend.from, in: trend))
                    Spacer(minLength: 2)
                    if trend.resolution > 1 { Text(trend.resolution == 60 ? language.text("按分钟") : language.text("按小时")) }
                    Spacer(minLength: 2)
                    Text(time(trend.through, in: trend))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(language.text("净变化趋势，\(trend.points.count) 条变化，\(time(latest.date, in: trend))，\(language.signedBytes(latest.deltaBytes))"))
        } else {
            Text(language.text("此时段暂无净变化"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func plot(_ trend: ActivityTrend, size: CGSize) -> some View {
        let inset: CGFloat = 4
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
        let tint = MetricView.changeTint(trend.points.last?.netBytes ?? 0)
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
            Path { path in
                var level: Int64 = 0
                path.move(to: CGPoint(x: inset, y: y(level)))
                for point in trend.points {
                    path.addLine(to: CGPoint(x: x(point.date), y: y(level)))
                    level = point.netBytes
                    path.addLine(to: CGPoint(x: x(point.date), y: y(level)))
                }
                path.addLine(to: CGPoint(x: inset + plotWidth, y: y(level)))
            }
            .stroke(tint, style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
            if let selected {
                Circle().fill(MetricView.changeTint(selected.deltaBytes))
                    .frame(width: 6, height: 6)
                    .position(x: x(selected.date), y: y(selected.netBytes))
                Text("\(time(selected.date, in: trend)) · \(language.signedBytes(selected.deltaBytes))")
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 3))
                    .padding(.leading, 4)
                    .frame(maxHeight: .infinity, alignment: selected.netBytes >= 0 ? .bottomLeading : .topLeading)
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

    private func time(_ date: Date, in trend: ActivityTrend) -> String {
        let showDate = !Calendar.current.isDate(trend.from, inSameDayAs: trend.through)
        return date.formatted(Date.FormatStyle(date: showDate ? .abbreviated : .omitted,
                                               time: trend.resolution == 1 ? .standard : .shortened,
                                               locale: language.locale))
    }
}
