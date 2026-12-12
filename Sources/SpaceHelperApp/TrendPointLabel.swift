import SwiftUI

struct TrendPointLabel: View {
    @Environment(\.interfaceScale) private var zoom
    let text: String
    let point: CGPoint

    var body: some View {
        TrendPointLabelLayout(point: point) {
            Text(text)
                .font(zoom.caption2.monospacedDigit().weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, zoom.points(4)).padding(.vertical, zoom.points(2))
                .background(.background.opacity(0.94), in: RoundedRectangle(cornerRadius: 3))
        }
        .allowsHitTesting(false)
    }
}

struct TrendPointLabelLayout: Layout {
    let point: CGPoint
    private let gap: CGFloat = 7
    private let inset: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let label = subviews.first else { return }
        let frame = frame(for: label.sizeThatFits(.unspecified), in: bounds)
        label.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
    }

    func frame(for label: CGSize, in bounds: CGRect) -> CGRect {
        let area = bounds.insetBy(dx: min(inset, bounds.width / 2), dy: min(inset, bounds.height / 2))
        let marker = CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y)
        let width = min(label.width, area.width)
        let height = min(label.height, area.height)
        let right = area.maxX - marker.x - gap
        let left = marker.x - gap - area.minX
        let above = marker.y - gap - area.minY
        let below = area.maxY - marker.y - gap
        let x = right >= width || right >= left ? marker.x + gap : marker.x - gap - width
        let y = above >= height || above >= below ? marker.y - gap - height : marker.y + gap
        // A wide label can sit above or below the point even when neither side fits.
        return CGRect(x: min(max(x, area.minX), area.maxX - width),
                      y: min(max(y, area.minY), area.maxY - height), width: width, height: height)
    }
}
