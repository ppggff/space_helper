import SwiftUI

struct TrendPointLabel: View {
    @Environment(\.interfaceScale) private var zoom
    let text: String
    let point: CGPoint
    let curves: [[CGPoint]]

    var body: some View {
        TrendPointLabelLayout(point: point, curves: curves) {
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
    let curves: [[CGPoint]]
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
        let area = CGRect(origin: .zero, size: bounds.size)
            .insetBy(dx: min(inset, bounds.width / 2), dy: min(inset, bounds.height / 2))
        let width = min(label.width, area.width)
        let height = min(label.height, area.height)
        let right = point.x + gap
        let left = point.x - gap - width
        let above = point.y - gap - height
        let below = point.y + gap
        let farX = area.maxX - width
        let farY = area.maxY - height
        let center = min(max(point.x - width / 2, area.minX), farX)
        // Try the four nearby quadrants before moving towards the plot edges.
        let candidates = [
            (right, above), (left, above), (right, below), (left, below),
            (center, above), (center, below), (center, area.minY), (center, farY),
            (area.minX, area.minY), (farX, area.minY), (area.minX, farY), (farX, farY)
        ]
        var best = CGRect.zero
        var fewest = Int.max
        for (x, y) in candidates {
            guard x >= area.minX, x <= farX, y >= area.minY, y <= farY else { continue }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            let padded = rect.insetBy(dx: -3, dy: -3)
            let hits = padded.contains(point) ? Int.max - 1 : intersections(with: padded, limit: fewest)
            if hits < fewest {
                best = rect.offsetBy(dx: bounds.minX, dy: bounds.minY)
                fewest = hits
                if hits == 0 { break }
            }
        }
        return best
    }

    // Each run is ordered by time. Clip to the label's x range before testing y
    // so a diagonal's bounding box doesn't exclude usable space beside it.
    private func intersections(with rect: CGRect, limit: Int) -> Int {
        var hits = 0
        for curve in curves {
            guard var start = curve.first, let end = curve.last, start.x <= rect.maxX, end.x >= rect.minX else { continue }
            if curve.count == 1 && rect.contains(start) { hits += 1 }
            for end in curve.dropFirst() {
                if start.x > rect.maxX { break }
                defer { start = end }
                guard end.x >= rect.minX else { continue }
                var a = start.y, b = end.y
                if end.x > start.x && a != b {
                    let slope = (b - a) / (end.x - start.x)
                    a += max(0, rect.minX - start.x) * slope
                    b -= max(0, end.x - rect.maxX) * slope
                }
                if min(a, b) <= rect.maxY && max(a, b) >= rect.minY {
                    hits += 1
                    if hits >= limit { return hits }
                }
            }
        }
        return hits
    }
}

extension TrendPointLabelLayout {
    static func checkPlacement() throws {
        let bounds = CGRect(x: 12, y: 8, width: 260, height: 100)
        let size = CGSize(width: 80, height: 18)
        let point = CGPoint(x: 130, y: 50)
        let steps = [CGPoint(x: 0, y: 32), CGPoint(x: 130, y: 32), point,
                     CGPoint(x: 160, y: 50), CGPoint(x: 160, y: 5), CGPoint(x: 260, y: 5)]
        let file = Self(point: point, curves: [steps]).frame(for: size, in: bounds)
        let disk = Self(point: point, curves: [[point, CGPoint(x: 240, y: 0)]]).frame(for: size, in: bounds)
        let gap = Self(point: point, curves: [[point], [CGPoint(x: 250, y: 20)]]).frame(for: size, in: bounds)
        let narrow = Self(point: .zero, curves: []).frame(for: CGSize(width: 300, height: 18), in: bounds)
        guard file.minY > bounds.minY + point.y,
              disk.maxX < bounds.minX + point.x,
              gap.minX > bounds.minX + point.x, gap.maxY < bounds.minY + point.y,
              [file, disk, gap, narrow].allSatisfy({ bounds.contains($0) && $0.height == size.height }) else {
            throw SelfTest.Failure("Trend label overlapped a curve or escaped the plot")
        }
        print("TREND_LABEL PASS (steps, diagonals, gaps and narrow plots)")
    }
}
