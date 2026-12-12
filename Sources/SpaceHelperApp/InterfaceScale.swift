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

    func sheetHeaderControl(_ zoom: InterfaceScale) -> some View {
        font(zoom.formDetail).controlSize(zoom.smallControl).fixedSize()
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
            let width = max(scale.points(740), geometry.size.width)
            let height = max(scale.points(560), geometry.size.height)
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
        print("INTERFACE_ZOOM PASS (90–150%, 5% steps, persisted settings and native text sizes)")
    }
}
