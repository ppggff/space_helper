import AppKit
import SwiftUI

struct TrendViewport {
    private(set) var historical: ClosedRange<Date>?

    mutating func reset() { historical = nil }

    func window(live: ClosedRange<Date>, earliest: Date) -> ClosedRange<Date>? {
        historical.map { Self.clamped(from: $0.lowerBound, span: $0.upperBound.timeIntervalSince($0.lowerBound),
                                      live: live, earliest: earliest) }
    }

    mutating func pan(_ fraction: Double, live: ClosedRange<Date>, earliest: Date) {
        let current = window(live: live, earliest: earliest) ?? live
        let span = current.upperBound.timeIntervalSince(current.lowerBound)
        move(from: current.lowerBound - fraction * span, span: span, live: live, earliest: earliest)
    }

    mutating func zoom(by factor: Double, anchor: Double, live: ClosedRange<Date>, earliest: Date) {
        guard factor.isFinite, factor > 0 else { return }
        let current = window(live: live, earliest: earliest) ?? live
        let span = current.upperBound.timeIntervalSince(current.lowerBound)
        let available = live.upperBound.timeIntervalSince(min(earliest, live.lowerBound))
        let nextSpan = min(available, max(min(10, span), span / factor))
        guard nextSpan > 0, abs(nextSpan - span) > 0.000_001 else { return }
        let start = current.lowerBound + (span - nextSpan) * anchor
        move(from: start, span: nextSpan, live: live, earliest: earliest)
    }

    private mutating func move(from start: Date, span: TimeInterval, live: ClosedRange<Date>, earliest: Date) {
        guard span > 0 else { return }
        let next = Self.clamped(from: start, span: span, live: live, earliest: earliest)
        if next != (window(live: live, earliest: earliest) ?? live) { historical = next }
    }

    private static func clamped(from start: Date, span: TimeInterval, live: ClosedRange<Date>, earliest: Date) -> ClosedRange<Date> {
        let lower = min(earliest, live.lowerBound)
        let clamped = max(lower, min(start, live.upperBound - span))
        return clamped...min(clamped + span, live.upperBound)
    }
}

struct TrendNavigation: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Binding var viewport: TrendViewport
    let live: ClosedRange<Date>
    let earliest: Date
    var rangeMode: Binding<Bool>?
    var hasSelectedRange = false
    var clearInspection: (() -> Void)?

    var body: some View {
        HStack(spacing: zoom.points(5)) {
            if let rangeMode {
                let title = language.text("框选时段")
                let selecting = rangeMode.wrappedValue
                iconButton("arrow.left.and.right") { rangeMode.wrappedValue.toggle() }
                    .background {
                        if selecting || hasSelectedRange {
                            RoundedRectangle(cornerRadius: zoom.points(3))
                                .fill(.primary.opacity(selecting ? 0.12 : 0.06))
                        }
                    }
                    .accessibilityAddTraits(selecting || hasSelectedRange ? .isSelected : [])
                    .accessibilityIdentifier("timeline-select-range")
                    .accessibilityLabel(title)
                    .accessibilityValue(language.text(selecting ? "正在框选" : hasSelectedRange ? "已选中时段" : "已关闭"))
                    .help(language.text(selecting ? "沿时间轴向左或向右拖动，再点一次取消框选。"
                        : hasSelectedRange ? "重新框选时段" : "开启后沿时间轴拖动选择时段。关闭后点按趋势图查看当时的目录占用。"))
            }
            zoomButton("缩短时间范围", icon: "plus", factor: 2)
            zoomButton("扩大时间范围", icon: "minus", factor: 0.5)
            if viewport.historical != nil || clearInspection != nil {
                TrendBackToLiveButton {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        viewport.reset()
                        clearInspection?()
                    }
                }
            }
        }
        .font(zoom.caption2)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func zoomButton(_ title: String.LocalizationValue, icon: String, factor: Double) -> some View {
        let label = language.text(title)
        var next = viewport
        next.zoom(by: factor, anchor: 0.5, live: live, earliest: earliest)
        return iconButton(icon) {
            viewport.zoom(by: factor, anchor: 0.5, live: live, earliest: earliest)
        }
        .disabled(next.historical == viewport.historical)
        .help(label)
        .accessibilityLabel(label)
    }

    private func iconButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: zoom.points(16), height: zoom.points(14)).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }
}

struct TrendBackToLiveButton: View {
    @Environment(\.interfaceLanguage) private var language
    let action: () -> Void

    var body: some View {
        Button(language.text("回到实时"), action: action)
            .buttonStyle(PanelLinkStyle())
            .accessibilityIdentifier("trend-back-to-live")
    }
}

struct TrendChartFrame<Summary: View, Plot: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Binding var viewport: TrendViewport
    let live: ClosedRange<Date>
    let earliest: Date
    let height: CGFloat
    let values: ClosedRange<Double>
    let kind: TrendAxisRange
    let initialMB: Binding<Int>?
    var allowsDragPan = true
    var rangeMode: Binding<Bool>? = nil
    var hasSelectedRange = false
    var clearInspection: (() -> Void)?
    @State private var liveAxis: TrendAxis?
    @ViewBuilder var summary: () -> Summary
    @ViewBuilder var plot: (TrendAxis?) -> Plot

    var body: some View {
        let browsing = viewport.historical != nil
        let axisRequest = initialMB.map {
            TrendAxis.Request(values: values, signed: kind == .folder, initialMB: $0.wrappedValue)
        }
        let axis = axisRequest?.fitting(browsing ? nil : liveAxis)
        let smaller = browsing ? nil : axis.flatMap { axisRequest?.contraction(from: $0) }
        VStack(spacing: zoom.points(8)) {
            HStack(alignment: .top, spacing: zoom.points(6)) {
                summary()
                    .frame(maxWidth: .infinity, alignment: .leading)
                TrendNavigation(viewport: $viewport, live: live, earliest: earliest,
                                rangeMode: rangeMode, hasSelectedRange: hasSelectedRange, clearInspection: clearInspection)
            }
            HStack(spacing: 0) {
                if let initialMB {
                    TrendAxisMenu(kind: kind, initialMB: initialMB)
                    .frame(width: zoom.points(TrendAxis.gutterWidth), alignment: .trailing)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.trailing, zoom.points(TrendAxis.labelGap))
                }
                plot(axis)
                    .modifier(TrendChartInteraction(viewport: $viewport, live: live, earliest: earliest,
                                                    allowsDragPan: allowsDragPan))
            }
            .frame(height: height)
        }
        .onChange(of: browsing ? nil : axis, initial: true) { _, current in
            if !browsing { liveAxis = current }
        }
        .task(id: smaller) {
            guard let smaller else { return }
            do { try await Task.sleep(for: .seconds(30), tolerance: .milliseconds(100)) } catch { return }
            if !Task.isCancelled { liveAxis = smaller }
        }
    }
}

struct TrendChartSummary<Content: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @State private var showingDetails = false
    let detail: String?
    let help: String
    var expandedDetail: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(1)) {
            HStack(spacing: zoom.points(5)) {
                content()
                if let expandedDetail {
                    Button {
                        showingDetails.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                            .padding(zoom.points(3))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(-zoom.points(3))
                    .accessibilityLabel(language.text("统计详情"))
                    .font(.system(size: zoom.points(9.5)))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .help(help)
                    .popover(isPresented: $showingDetails) {
                        ScrollView {
                            Text(verbatim: expandedDetail)
                                .font(zoom.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(nil)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(width: zoom.points(320))
                        .frame(maxHeight: zoom.points(260))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(zoom.points(12))
                    }
                }
            }
            Text(detail ?? " ")
                .font(.system(size: zoom.points(9.5)))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .help(help)
                .accessibilityHidden(detail == nil)
        }
    }
}

struct TrendTimeAxis: View {
    @Environment(\.interfaceScale) private var zoom
    let start: String
    let end: String
    var detail: String? = nil

    static let plotInset: CGFloat = 4
    static let rowHeight: CGFloat = 16

    private func labels(_ note: String?) -> some View {
        HStack(spacing: 0) {
            Text(start).truncationMode(.head)
            Spacer(minLength: zoom.points(4))
            if let note {
                Text(note)
                Spacer(minLength: zoom.points(4))
            }
            Text(end).truncationMode(.head)
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if let detail { labels(detail) }
            labels(nil)
        }
        .modifier(TrendAxisText())
        .help([start, detail, end].compactMap { $0 }.joined(separator: " · "))
        .frame(height: zoom.points(Self.rowHeight))
        .padding(.horizontal, zoom.points(Self.plotInset))
    }

    static func label(_ date: Date, in range: ClosedRange<Date>, historical: Bool, precise: Bool,
                      language: InterfaceLanguage) -> String {
        let showDate = !Calendar.current.isDate(range.lowerBound, inSameDayAs: range.upperBound)
            || (historical && !Calendar.current.isDateInToday(date))
        return date.formatted(Date.FormatStyle(date: showDate ? .abbreviated : .omitted,
                                               time: precise ? .standard : .shortened, locale: language.locale))
    }
}

/// Both charts use the dashboard's scroll monitor so a swipe has a single owner.
final class TrendChartInput {
    weak var region: TrendChartGestureRegion.Region?
}

struct TrendChartInteraction: ViewModifier {
    @Environment(\.interfaceScale) private var zoom
    @Binding var viewport: TrendViewport
    let live: ClosedRange<Date>
    let earliest: Date
    var allowsDragPan = true
    @State private var previousMagnification: CGFloat = 1
    @State private var previousTranslation: CGFloat = 0

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let inset = zoom.points(TrendTimeAxis.plotInset)
            let plotWidth = max(1, geometry.size.width - 2 * inset)
            content
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .simultaneousGesture(MagnifyGesture(minimumScaleDelta: 0.002)
                    .onChanged { current in
                        let anchor = min(1, max(0, (current.startLocation.x - inset) / plotWidth))
                        let factor = current.magnification / previousMagnification
                        previousMagnification = current.magnification
                        viewport.zoom(by: factor, anchor: anchor, live: live, earliest: earliest)
                    }
                    .onEnded { _ in previousMagnification = 1 })
                .simultaneousGesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .onChanged { value in
                        let delta = value.translation.width - previousTranslation
                        previousTranslation = value.translation.width
                        viewport.pan(delta / plotWidth, live: live, earliest: earliest)
                    }
                    .onEnded { _ in previousTranslation = 0 }, including: allowsDragPan ? .all : .subviews)
                .background(TrendChartGestureRegion { delta in
                    viewport.pan(delta / plotWidth, live: live, earliest: earliest)
                })
        }
    }
}

struct TrendChartGestureRegion: NSViewRepresentable {
    @Environment(\.trendChartInput) private var input
    let scroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> Region { Region() }

    func updateNSView(_ view: Region, context: Context) {
        if view.input !== input {
            view.unregister()
            view.input = input
        }
        input?.region = view
        view.scroll = scroll
    }

    static func dismantleNSView(_ view: Region, coordinator: ()) { view.unregister() }

    final class Region: NSView {
        weak var input: TrendChartInput?
        var scroll: ((CGFloat) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func unregister() {
            if input?.region === self { input?.region = nil }
            scroll = nil
        }

        func contains(windowPoint: CGPoint) -> Bool {
            let point = convert(windowPoint, from: nil)
            return !isHiddenOrHasHiddenAncestor && bounds.contains(point) && visibleRect.contains(point)
        }
    }
}

private struct TrendChartInputKey: EnvironmentKey {
    static let defaultValue: TrendChartInput? = nil
}

extension EnvironmentValues {
    var trendChartInput: TrendChartInput? {
        get { self[TrendChartInputKey.self] }
        set { self[TrendChartInputKey.self] = newValue }
    }
}
