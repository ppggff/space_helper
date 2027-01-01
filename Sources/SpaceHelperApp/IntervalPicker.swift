import AppKit
import SwiftUI

struct IntervalPicker: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Binding var interval: ChangeInterval
    var byPath: Binding<Bool>?
    @State private var editing = false

    var body: some View {
        Button { editing.toggle() } label: {
            HStack(spacing: zoom.points(4)) {
                Text(language.text(interval.label)).monospacedDigit()
                Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(.secondary)
            }
        }
        .controlSize(zoom.smallControl)
        .fixedSize()
        .help(language.text("时间范围"))
        .accessibilityLabel(language.text("时间范围"))
        .accessibilityValue(language.text(interval.label))
        .accessibilityIdentifier("change-interval")
        .popover(isPresented: $editing, arrowEdge: .bottom) {
            IntervalPickerContent(interval: $interval, byPath: byPath)
        }
    }
}

struct IntervalPickerContent: View {
    @Environment(\.interfaceScale) private var zoom
    @Binding var interval: ChangeInterval
    var byPath: Binding<Bool>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            IntervalSlider(interval: $interval)
            if let byPath {
                Divider()
                ChangeMeasurePicker(byPath: byPath)
            }
        }
        .scalePanelPopover(zoom)
    }
}

struct ChangeMeasurePicker: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Binding var byPath: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(6)) {
            HStack {
                Text(language.text("变化统计")).font(zoom.formDetail.bold())
                Spacer()
                ScaledSegments(title: language.text("变化统计"), labels: [language.text("实际占用"), language.text("按路径")],
                               selection: Binding { byPath ? 1 : 0 } set: { byPath = $0 == 1 }, zoom: zoom)
                .fixedSize()
                .accessibilityIdentifier("change-measure")
            }
            Text(language.text(byPath ? "每个路径都按完整大小计算，克隆和硬链接会重复计入。" : "克隆和硬链接共用的空间只计一次。"))
                .font(zoom.caption2).foregroundStyle(.secondary)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: zoom.points(IntervalSlider.width), alignment: .leading)
        .padding(zoom.points(10))
    }
}

/// The segmented picker of SwiftUI keeps one text size at every control size.
struct ScaledSegments: NSViewRepresentable {
    let title: String
    let labels: [String]
    @Binding var selection: Int
    let zoom: InterfaceScale

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let view = NSSegmentedControl(labels: labels, trackingMode: .selectOne,
                                      target: context.coordinator, action: #selector(Coordinator.select))
        view.segmentDistribution = .fillEqually
        return view
    }

    func updateNSView(_ view: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        for (index, label) in labels.enumerated() { view.setLabel(label, forSegment: index) }
        view.controlSize = zoom.smallControl == .regular ? .regular : .small
        view.font = .systemFont(ofSize: zoom.points(11))
        view.selectedSegment = selection
        view.setAccessibilityLabel(title)
        view.invalidateIntrinsicContentSize()
    }

    @MainActor final class Coordinator: NSObject {
        var parent: ScaledSegments
        init(_ parent: ScaledSegments) { self.parent = parent }
        @objc func select(_ sender: NSSegmentedControl) { parent.selection = sender.selectedSegment }
    }
}

/// The stops are unevenly spaced in time, so the slider moves by position.
/// Dragging only previews the name. Each new range is a query, so it is
/// applied when the drag ends.
struct IntervalSlider: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Binding var interval: ChangeInterval
    @State private var position: Double
    @State private var dragging = false

    static let width: CGFloat = 292
    private static let stops = ChangeInterval.allCases

    init(interval: Binding<ChangeInterval>) {
        _interval = interval
        _position = State(initialValue: Self.position(of: interval.wrappedValue))
    }

    static func position(of interval: ChangeInterval) -> Double {
        Double(stops.firstIndex(of: interval) ?? 0)
    }

    static func stop(at position: Double) -> ChangeInterval {
        stops[min(max(0, Int(position.rounded())), stops.count - 1)]
    }

    var body: some View {
        let shown = Self.stop(at: position)
        let width = zoom.points(Self.width)
        // The end ticks sit half a knob inside the track.
        let inset: CGFloat = zoom.smallControl == .regular ? 10 : 5
        let column = (width - 2 * inset) / CGFloat(Self.stops.count - 1)
        VStack(spacing: zoom.points(6)) {
            HStack {
                Text(language.text("时间范围")).font(zoom.formDetail.bold())
                Spacer()
                Text(language.text(shown.label)).font(zoom.formDetail).monospacedDigit()
            }
            Slider(value: $position, in: 0...Double(Self.stops.count - 1), step: 1) {
                Text(language.text("时间范围"))
            } onEditingChanged: { editing in
                dragging = editing
                if !editing { apply(position) }
            }
            .labelsHidden()
            .accessibilityValue(language.text(shown.label))
            .accessibilityIdentifier("change-interval-slider")
            HStack(spacing: 0) {
                ForEach(Self.stops, id: \.self) { stop in
                    Button { interval = stop } label: {
                        Text(shortLabel(stop))
                            .font(zoom.caption2).monospacedDigit()
                            .foregroundStyle(stop == shown ? Color.accentColor : .secondary)
                            .lineLimit(1)
                            // The end labels line up with the text above and below.
                            .frame(width: stop == Self.stops.first || stop == Self.stops.last ? column / 2 + inset : column,
                                   alignment: stop == Self.stops.first ? .leading : stop == Self.stops.last ? .trailing : .center)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(width: width)
        .padding(zoom.points(10))
        .fixedSize()
        // The keyboard and assistive tools change the value without a drag.
        .onChange(of: position) { _, value in
            if !dragging { apply(value) }
        }
        .onChange(of: interval) { _, value in
            if !dragging { position = Self.position(of: value) }
        }
    }

    private func apply(_ position: Double) {
        let stop = Self.stop(at: position)
        if stop != interval { interval = stop }
    }

    private func shortLabel(_ interval: ChangeInterval) -> String {
        let minutes = Int(interval.seconds) / 60
        if minutes < 60 { return language.text("\(minutes)分") }
        let hours = minutes / 60
        return hours <= 24 ? language.text("\(hours)时") : language.text("\(hours / 24)天")
    }
}
