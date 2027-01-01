import SwiftUI

/// Occupancy on the left and the change on the right, below a row's text.
struct RowBars: View {
    @Environment(\.interfaceScale) private var zoom
    let share: Double?
    /// Nil leaves the whole width to the occupancy bar.
    var delta: Int64?
    var changeScale: UInt64 = 0

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: zoom.points(12)) {
                OccupancyBar(share: share)
                if let delta {
                    ChangeBar(delta: delta, scale: changeScale)
                        .frame(width: min(zoom.points(120), geometry.size.width * 0.3))
                }
            }
        }
        .frame(height: zoom.points(3))
    }
}

/// Shrinkage grows left and growth grows right from a shared center line.
/// Every row in a list uses the same `scale`, so lengths can be compared.
struct ChangeBar: View {
    @Environment(\.interfaceScale) private var zoom
    let delta: Int64
    let scale: UInt64

    static func fraction(_ delta: Int64, scale: UInt64) -> Double {
        scale == 0 ? 0 : min(1, Double(delta.magnitude) / Double(scale))
    }

    var body: some View {
        GeometryReader { geometry in
            let half = geometry.size.width / 2
            let length = max(1, half * Self.fraction(delta, scale: scale))
            let radius = zoom.points(1.5)
            let growing = delta > 0
            if delta != 0 {
                ZStack {
                    Capsule().fill(.quaternary.opacity(0.2))
                    UnevenRoundedRectangle(topLeadingRadius: growing ? 0 : radius, bottomLeadingRadius: growing ? 0 : radius,
                                           bottomTrailingRadius: growing ? radius : 0, topTrailingRadius: growing ? radius : 0)
                        .fill(MetricView.changeTint(delta))
                        .frame(width: length)
                        .position(x: growing ? half + length / 2 : half - length / 2, y: geometry.size.height / 2)
                }
                .overlay {
                    Rectangle().fill(.secondary.opacity(0.25))
                        .frame(width: 1, height: zoom.points(7))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct OccupancyBar: View {
    let share: Double?

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(.quaternary.opacity(0.2))
                if let share {
                    RoundedRectangle(cornerRadius: 2).fill(.blue.opacity(0.32))
                        .frame(width: geometry.size.width * min(1, max(0, share)))
                }
            }
        }
    }
}
