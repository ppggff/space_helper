import SwiftUI

enum InterfaceScale: Int, CaseIterable, Codable {
    case smaller = 90, percent95 = 95, actual = 100
    case percent105 = 105, percent110 = 110, percent115 = 115, percent120 = 120
    case percent125 = 125, percent130 = 130, percent135 = 135, percent140 = 140
    case percent145 = 145, largest = 150

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        self = (try? value.decode(Int.self)).flatMap(Self.init(rawValue:)) ?? .actual
    }

    var factor: CGFloat { CGFloat(rawValue) / 100 }
    var minimumViewport: CGSize { CGSize(width: points(740), height: points(560)) }
    var label: String { "\(rawValue)%" }

    func stepped(by amount: Int) -> Self {
        guard let index = Self.allCases.firstIndex(of: self) else { return self }
        return Self.allCases[min(max(0, index + amount), Self.allCases.count - 1)]
    }

    // Scale the layout and the font before drawing. A transform on the whole
    // window magnifies already rasterized text, symbols and chart layers.
    func points(_ value: CGFloat) -> CGFloat { value * factor }

    var body: Font { font(.body, fallback: .body) }
    var caption: Font { font(.caption, fallback: .caption1) }
    var caption2: Font { font(.caption2, fallback: .caption2) }
    var callout: Font { font(.callout, fallback: .callout) }
    var headline: Font { font(.headline, fallback: .headline) }
    var subheadline: Font { font(.subheadline, fallback: .subheadline) }
    var title2: Font { font(.title2, fallback: .title2) }

    // Keep settings and sheets independent of the font inferred by controlSize.
    var formBody: Font { .system(size: points(13)) }
    var formTitle: Font { formBody.bold() }
    var formDetail: Font { .system(size: points(11)) }

    private func font(_ base: Font, fallback: NSFont.TextStyle) -> Font {
        guard self != .actual else { return base }
        if #available(macOS 26, *) { return base.scaled(by: factor) }
        let native = NSFont.preferredFont(forTextStyle: fallback)
        return Font(NSFontManager.shared.convert(native, toSize: points(native.pointSize)))
    }

    // AppKit-backed controls have discrete intrinsic sizes.
    var regularControl: ControlSize { rawValue >= 125 ? .large : .regular }
    var smallControl: ControlSize { rawValue >= 115 ? .regular : .small }
    var miniControl: ControlSize { rawValue >= 115 ? .small : .mini }
}

private struct InterfaceScaleKey: EnvironmentKey {
    static let defaultValue = InterfaceScale.actual
}

extension EnvironmentValues {
    var interfaceScale: InterfaceScale {
        get { self[InterfaceScaleKey.self] }
        set { self[InterfaceScaleKey.self] = newValue }
    }
}

extension View {
    func scaleAppSheet() -> some View { modifier(InterfaceDefaults(isSheet: true)) }

    /// For a popover of a panel, which uses the compact text and controls around it.
    func scalePanelPopover(_ zoom: InterfaceScale) -> some View {
        font(zoom.formDetail).controlSize(zoom.smallControl)
    }

    func sheetHeaderControl(_ zoom: InterfaceScale) -> some View {
        scalePanelPopover(zoom).fixedSize()
    }
}

private struct InterfaceDefaults: ViewModifier {
    @Environment(\.interfaceScale) private var scale

    var isSheet = false

    func body(content: Content) -> some View {
        content
            .font(isSheet ? scale.formBody : (scale == .actual ? nil : scale.body))
            .controlSize(scale.regularControl)
    }
}

struct ScaledWindowContent<Content: View>: View {
    let scale: InterfaceScale
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geometry in
            let width = max(scale.minimumViewport.width, geometry.size.width)
            let height = max(scale.minimumViewport.height, geometry.size.height)
            let axes: Axis.Set = [
                width > geometry.size.width + 0.5 ? .horizontal : [],
                height > geometry.size.height + 0.5 ? .vertical : []
            ]
            ScrollView(axes) {
                content()
                    .modifier(InterfaceDefaults())
                    .frame(width: width, height: height)
            }
            .defaultScrollAnchor(.topLeading)
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .clipped()
        }
        .background(ZoomWindowAttachment(scale: scale))
        .environment(\.interfaceScale, scale)
    }
}

extension InterfaceScale {
    @MainActor static func checkZoom() throws {
        let levels = Self.allCases
        guard levels.map(\.rawValue) == Array(stride(from: 90, through: 150, by: 5)),
              smaller.stepped(by: -1) == .smaller, largest.stepped(by: 1) == .largest else {
            throw SelfTest.Failure("Unexpected interface zoom range")
        }
        var previousWidth: CGFloat = 0
        for (index, level) in levels.enumerated() {
            let persisted = try JSONDecoder().decode(Self.self, from: Data(String(level.rawValue).utf8))
            let width = NSHostingView(rootView: Text("当前目录与变化 Space Helper 123456")
                .font(level.caption2).fixedSize()).fittingSize.width
            guard persisted == level, level.stepped(by: -1) == levels[max(0, index - 1)],
                  level.stepped(by: 1) == levels[min(levels.count - 1, index + 1)],
                  width > previousWidth else {
                throw SelfTest.Failure("Interface zoom or native text measurement failed at \(level.label): \(previousWidth) -> \(width)")
            }
            previousWidth = width
        }
        let frame = NSRect(x: 500, y: 90, width: 800, height: 650)
        let screen = NSRect(x: 0, y: 0, width: 1320, height: 850)
        var sizing = ZoomWindowSize()
        func target(_ rect: NSRect, _ from: Self, _ to: Self) -> NSRect {
            sizing.target(frame: rect, content: .init(width: rect.width, height: rect.height - 40),
                          visible: screen, from: from, to: to)
        }
        let grown = target(frame, .actual, .largest)
        guard screen.contains(grown), grown.width == 1110, grown.height == 850,
              target(grown, .largest, .actual) == frame,
              target(frame, .actual, .percent105) == frame else {
            throw SelfTest.Failure("Window zoom exceeded screen or failed to restore size")
        }
        var manual = target(frame, .actual, .largest)
        manual.size.width = 950
        guard target(manual, .largest, .actual).width == 950 else {
            throw SelfTest.Failure("Zoom reset overrode a manual resize")
        }
        print("INTERFACE_ZOOM PASS (90–150%, 5% steps, persisted settings and native text sizes)")
    }
}

/// Keep the user's size as the floor only while the app is borrowing
/// extra space. A manual resize establishes a new floor on that axis.
private struct ZoomWindowSize {
    private var original: NSRect?
    private var applied: NSRect?

    mutating func target(frame: NSRect, content: NSSize, visible: NSRect,
                         from previous: InterfaceScale, to scale: InterfaceScale) -> NSRect {
        var base = original ?? frame
        if let applied {
            if abs(frame.width - applied.width) > 1 { base.size.width = frame.width }
            if abs(frame.height - applied.height) > 1 { base.size.height = frame.height }
            if abs(frame.minX - applied.minX) > 1 { base.origin.x = frame.minX }
            if abs(frame.maxY - applied.maxY) > 1 { base.origin.y = frame.maxY - base.height }
        }
        func fit(_ current: CGFloat, _ initial: CGFloat, _ available: CGFloat,
                 _ needed: CGFloat, _ screen: CGFloat) -> CGFloat {
            let required = ceil(needed + max(0, current - available))
            if scale.rawValue > previous.rawValue { return max(current, min(screen, required)) }
            return min(current, max(initial, required))
        }
        let minimum = scale.minimumViewport
        let width = fit(frame.width, base.width, content.width, minimum.width, visible.width)
        let height = fit(frame.height, base.height, content.height, minimum.height, visible.height)
        guard width != frame.width || height != frame.height else { return frame }
        let x = min(max(visible.minX, base.minX), max(visible.minX, visible.maxX - width))
        let y = min(max(visible.minY, base.maxY - height), max(visible.minY, visible.maxY - height))
        let result = NSRect(x: x, y: y, width: width, height: height)
        original = result.size == base.size ? nil : base
        applied = original == nil ? nil : result
        return result
    }
}

private struct ZoomWindowAttachment: NSViewRepresentable {
    let scale: InterfaceScale

    func makeNSView(context: Context) -> Attachment { Attachment() }
    func updateNSView(_ view: Attachment, context: Context) { view.update(scale) }

    final class Attachment: NSView {
        private var current: InterfaceScale?
        private var pending: InterfaceScale?
        private var sizing = ZoomWindowSize()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(_ scale: InterfaceScale) {
            guard let current, window != nil else { self.current = scale; return }
            guard pending != scale else { return }
            if pending == nil && current == scale { return }
            pending = scale
            DispatchQueue.main.async { [weak self] in self?.applyPendingScale() }
        }

        private func applyPendingScale() {
            guard let next = pending, let previous = current else { return }
            pending = nil
            current = next
            guard next != previous, let window, let screen = window.screen,
                  !window.styleMask.contains(.fullScreen), !window.isMiniaturized,
                  !window.inLiveResize, bounds.width > 0, bounds.height > 0 else { return }
            let frame = sizing.target(frame: window.frame, content: bounds.size, visible: screen.visibleFrame,
                                      from: previous, to: next)
            if frame != window.frame { window.setFrame(frame, display: true) }
        }
    }
}
