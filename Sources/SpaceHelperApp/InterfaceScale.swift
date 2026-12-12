import SwiftUI

enum InterfaceScale: Int, CaseIterable, Codable {
    case smaller = 90
    case actual = 100
    case larger = 110
    case large = 125
    case largest = 150

    var factor: CGFloat { CGFloat(rawValue) / 100 }
    var label: String { "\(rawValue)%" }

    func stepped(by amount: Int) -> Self {
        let index = Self.allCases.firstIndex(of: self) ?? 1
        return Self.allCases[min(max(0, index + amount), Self.allCases.count - 1)]
    }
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
    func scaleAppSheet() -> some View { modifier(ScaledSheet()) }
}

private struct ScaledSheet: ViewModifier {
    @Environment(\.interfaceScale) private var scale

    func body(content: Content) -> some View {
        if scale == .actual {
            content
        } else {
            IntrinsicZoom(factor: scale.factor) {
                content.scaleEffect(scale.factor, anchor: .topLeading)
            }
        }
    }
}

private struct IntrinsicZoom: Layout {
    let factor: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let logical = ProposedViewSize(width: proposal.width.map { $0 / factor }, height: proposal.height.map { $0 / factor })
        let size = content.sizeThatFits(logical)
        return CGSize(width: size.width * factor, height: size.height * factor)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width / factor, height: bounds.height / factor))
    }
}

struct ScaledWindowContent<Content: View>: View {
    let scale: InterfaceScale
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geometry in
            let factor = scale.factor
            let width = max(740, geometry.size.width / factor)
            let height = max(560, geometry.size.height / factor)
            let scaledWidth = width * factor
            let scaledHeight = height * factor
            let axes: Axis.Set = [
                scaledWidth > geometry.size.width + 0.5 ? .horizontal : [],
                scaledHeight > geometry.size.height + 0.5 ? .vertical : []
            ]
            if axes.isEmpty {
                fittedContent(width: width, height: height, factor: factor)
            } else {
                ScrollView(axes) {
                    fittedContent(width: width, height: height, factor: factor)
                }
            }
        }
    }

    private func fittedContent(width: CGFloat, height: CGFloat, factor: CGFloat) -> some View {
        content()
            .frame(width: width, height: height)
            .scaleEffect(factor, anchor: .topLeading)
            .frame(width: width * factor, height: height * factor, alignment: .topLeading)
    }
}
