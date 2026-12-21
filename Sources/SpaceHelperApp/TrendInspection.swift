import SwiftUI

/// Shared by the two chart types. The viewport belongs to the dashboard so
/// replacing a plot or rearranging panes cannot discard an inspection.
struct TrendInspection {
    var viewport = TrendViewport()
    var selectingRange = false
    private(set) var selection: TimelineSelection?
    private(set) var source = DashboardStorageScope.directory

    mutating func commit(_ value: TimelineSelection, from source: DashboardStorageScope, in domain: ClosedRange<Date>) {
        viewport.pin(domain)
        selection = value
        self.source = source
        selectingRange = false
    }

    mutating func reset() { self = Self() }

    var hasRange: Bool {
        if case .range = selection { return true }
        return false
    }

    // A folder trend can end on a minute boundary while a disk observation
    // has subsecond precision. Keep the selected window during a scope switch.
    func limits(live: ClosedRange<Date>, earliest: Date) -> ClosedRange<Date> {
        guard let pinned = viewport.historical, selection != nil else { return min(earliest, live.lowerBound)...live.upperBound }
        return min(earliest, live.lowerBound, pinned.lowerBound)...max(live.upperBound, pinned.upperBound)
    }
}

struct TrendTimeScale: Equatable {
    let domain: ClosedRange<Date>
    let inset: CGFloat
    let width: CGFloat

    init(_ domain: ClosedRange<Date>, width: CGFloat, inset: CGFloat) {
        self.domain = domain
        self.inset = inset
        self.width = max(0, width - 2 * inset)
    }

    var duration: TimeInterval { domain.upperBound.timeIntervalSince(domain.lowerBound) }

    func x(_ date: Date) -> CGFloat {
        guard duration > 0 else { return inset }
        return inset + width * min(1, max(0, date.timeIntervalSince(domain.lowerBound) / duration))
    }

    func date(_ x: CGFloat) -> Date {
        domain.lowerBound + duration * min(1, max(0, (x - inset) / max(1, width)))
    }

    func tolerance(_ points: CGFloat) -> TimeInterval { duration * points / max(1, width) }

    func range(from start: CGFloat, to end: CGFloat) -> ClosedRange<Date>? {
        guard width > 0, abs(end - start) >= 5 else { return nil }
        let a = date(start), b = date(end)
        return a == b ? nil : min(a, b)...max(a, b)
    }
}

struct TrendPlotInteraction<Sample: Equatable, Label: View>: ViewModifier {
    @Environment(\.interfaceScale) private var zoom
    @Binding var inspection: TrendInspection
    let source: DashboardStorageScope
    let scale: TrendTimeScale
    let limits: ClosedRange<Date>
    let presented: TimelineSelection?
    let sample: (Date, TimeInterval) -> Sample?
    let sampleDate: KeyPath<Sample, Date>
    @ViewBuilder var label: (Sample) -> Label

    private struct Drag {
        let scale: TrendTimeScale
        let selecting: Bool
        let point: Date
        var moved = false
        var range: ClosedRange<Date>?
    }
    @State private var drag: Drag?
    @GestureState private var dragging = false

    private func hit(_ x: CGFloat?) -> Sample? {
        guard let x, scale.width > 0 else { return nil }
        return sample(scale.date(x), scale.tolerance(zoom.points(6)))
    }

    @ViewBuilder private var overlay: some View {
        let selection = drag?.range.map(TimelineSelection.range) ?? presented
        switch selection {
        case .range(let range) where range.overlaps(scale.domain):
            let left = scale.x(range.lowerBound)
            Rectangle().fill(Color.accentColor.opacity(0.22))
                .overlay { Rectangle().strokeBorder(Color.accentColor.opacity(0.65)) }
                .frame(width: max(1, scale.x(range.upperBound) - left))
                .offset(x: left)
        case .point(let date) where scale.domain.contains(date):
            Rectangle().fill(Color.accentColor.opacity(0.85)).frame(width: 1).offset(x: scale.x(date))
        default: EmptyView()
        }
    }

    func body(content: Content) -> some View {
        let gesture = DragGesture(minimumDistance: 0)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                let start = value.startLocation.x
                var current = drag ?? Drag(scale: scale, selecting: inspection.selectingRange,
                                           point: hit(start)?[keyPath: sampleDate] ?? scale.date(start))
                let dx = value.translation.width
                if current.selecting {
                    current.range = current.scale.range(from: value.startLocation.x, to: value.location.x)
                } else {
                    current.moved = current.moved || max(abs(dx), abs(value.translation.height)) >= 3
                    if current.moved, abs(dx) >= 3 || inspection.viewport.historical != nil, current.scale.width > 0, current.scale.duration > 0 {
                        var viewport = TrendViewport()
                        viewport.pin(current.scale.domain)
                        viewport.pan(dx / current.scale.width, live: limits, earliest: limits.lowerBound)
                        if inspection.viewport.historical != nil || viewport.historical != current.scale.domain {
                            inspection.viewport = viewport
                        }
                    }
                }
                drag = current
            }
            .onEnded { value in
                defer { drag = nil }
                guard let current = drag, current.scale.width > 0 else { return }
                let selection: TimelineSelection
                if current.selecting {
                    guard let range = current.scale.range(from: value.startLocation.x, to: value.location.x) else { return }
                    selection = .range(range)
                } else {
                    guard !current.moved, max(abs(value.translation.width), abs(value.translation.height)) < 3 else { return }
                    selection = .point(current.point)
                }
                inspection.commit(selection, from: source, in: current.scale.domain)
            }
        content
            .overlay(alignment: .leading) { overlay.allowsHitTesting(false) }
            .modifier(TrendHover(select: hit) { point in
                if !dragging { label(point) }
            })
            .contentShape(Rectangle())
            .highPriorityGesture(gesture)
            .onChange(of: dragging) { _, active in if !active { drag = nil } }
    }
}

extension VolumeCapacityTrend {
    func observation(at date: Date, tolerance: TimeInterval) -> VolumeChartPoint? {
        guard range.contains(date) else { return nil }
        // A wide plot can map hours to a few pixels. A known outage
        // between segments must stay selectable as empty time.
        if segments.count > 1 {
            for i in 1..<segments.count {
                if let before = segments[i - 1].last, let after = segments[i].first,
                   before.date < date, date < after.date { return nil }
            }
        }
        var best: VolumeChartPoint?
        var distance = min(tolerance, Self.maximumSampleGap)
        for segment in segments {
            guard let first = segment.first, let last = segment.last,
                  first.date <= date + distance, last.date >= date - distance else { continue }
            var low = 0, high = segment.count
            while low < high {
                let mid = (low + high) / 2
                if segment[mid].date < date { low = mid + 1 } else { high = mid }
            }
            for i in max(0, low - 1)...min(segment.count - 1, low) where !segment[i].isInterpolated {
                let delta = abs(segment[i].date.timeIntervalSince(date))
                if delta < distance || (delta == distance && best == nil) {
                    best = segment[i]
                    distance = delta
                }
            }
        }
        return best
    }
}

struct TrendPlotArea<Plot: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let domain: ClosedRange<Date>
    let axis: TrendAxis?
    let historical: Bool
    var precise = false
    var detail: String?
    @ViewBuilder var plot: (CGSize, TrendTimeScale) -> Plot

    var body: some View {
        let seconds = precise || domain.upperBound.timeIntervalSince(domain.lowerBound) <= 120
        VStack(spacing: zoom.points(2)) {
            GeometryReader { geometry in
                plot(geometry.size, TrendTimeScale(domain, width: geometry.size.width, inset: zoom.points(TrendTimeAxis.plotInset)))
                    .background(TrendAxisGrid(axis: axis).equatable())
            }
            TrendTimeAxis(start: TrendTimeAxis.label(domain.lowerBound, in: domain, historical: historical, precise: seconds, language: language),
                          end: TrendTimeAxis.label(domain.upperBound, in: domain, historical: historical, precise: seconds, language: language),
                          detail: detail)
        }
    }
}
