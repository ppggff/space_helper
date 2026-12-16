import SwiftUI

/// A live chart keeps its current ticks until the data no longer fits or a
/// materially smaller range has remained suitable for a while.
struct TrendAxis: Equatable {
    let lower: Double
    let upper: Double
    let signed: Bool
    let initialMB: Int
    var span: Double { upper - lower }
    static let labelWidth: CGFloat = 45
    // Long ticks can use the card's inner padding without moving the plot.
    static let gutterWidth: CGFloat = labelWidth - 8
    static let labelGap: CGFloat = 6
    static let verticalInset: CGFloat = 8

    static let fontSize: CGFloat = 8.5

    // Use one precision for all ticks. Never round two neighboring ticks
    // to the same value just to fit a narrow, custom disk range.
    func tickLabels(divisions: Int, zoom: InterfaceScale) -> [String] {
        let font = NSFont.monospacedDigitSystemFont(ofSize: zoom.points(Self.fontSize), weight: .regular)
        var best = [String]()
        for digits in (0...5).reversed() {
            let labels = (0...divisions).map {
                label(upper - Double($0) / Double(divisions) * span, digits: digits)
            }
            guard best.isEmpty || Set(labels).count == labels.count else { break }
            best = labels
            if labels.allSatisfy({ ($0 as NSString).size(withAttributes: [.font: font]).width <= zoom.points(Self.labelWidth) }) {
                break
            }
        }
        return best
    }

    struct Request {
        let values: ClosedRange<Double>
        let signed: Bool
        var initialMB = 0

        private var initialBytes: Double { Double(initialMB) * 1_000_000 }

        private func roundedUp(_ value: Double) -> Double {
            let unit = pow(10, floor(log10(value)))
            if value <= unit { return unit }
            if value <= 2 * unit { return 2 * unit }
            if value <= 5 * unit { return 5 * unit }
            return 10 * unit
        }

        var preferred: TrendAxis {
            if signed {
                let peak = max(abs(values.lowerBound), abs(values.upperBound))
                let bound = initialMB > 0 && peak <= initialBytes ? initialBytes : roundedUp(max(10_000, peak))
                return TrendAxis(lower: -bound, upper: bound, signed: true, initialMB: initialMB)
            }
            let spread = values.upperBound - values.lowerBound
            if initialMB > 0 && spread <= initialBytes {
                // Center on a quarter-division when possible. For an almost full
                // range, clamp the origin so neither endpoint can be clipped.
                let step = initialBytes / 4
                let middle = (values.lowerBound + spread / 2) / step
                let snapped = (middle.rounded() - 2) * step
                let bottom = max(0, values.upperBound - initialBytes, min(values.lowerBound, snapped))
                return TrendAxis(lower: bottom, upper: bottom + initialBytes, signed: false, initialMB: initialMB)
            }
            // Leave at least half a division of headroom after centering on
            // a grid line. A quiet disk still spans at least one decimal GB.
            let third = spread / 3
            let step = initialMB == 0 && third <= 250_000_000 ? 250_000_000 : roundedUp(third)
            let center = ((values.upperBound + values.lowerBound) / (2 * step)).rounded()
            let bottom = max(0, center - 2) * step
            return TrendAxis(lower: bottom, upper: bottom + 4 * step, signed: false, initialMB: initialMB)
        }

        func fitting(_ previous: TrendAxis?) -> TrendAxis {
            guard let previous, signed == previous.signed, initialMB == previous.initialMB,
                  values.lowerBound >= previous.lower, values.upperBound <= previous.upper else { return preferred }
            return previous
        }

        func contraction(from axis: TrendAxis) -> TrendAxis? {
            let next = preferred
            // A chosen range can sit between automatic steps. Always allow it
            // to return after the delay, even if it is less than 2x smaller.
            if initialMB > 0, next.span < axis.span, next.span == initialBytes * (signed ? 2 : 1) {
                return next
            }
            guard next.span <= axis.span / 2 else { return nil }
            // Avoid bouncing between adjacent ranges near a tick boundary.
            if signed && next.span == axis.span / 2 &&
                max(abs(values.lowerBound), abs(values.upperBound)) > next.upper * 0.9 { return nil }
            return next
        }
    }

    func label(_ value: Double, digits: Int = 5) -> String {
        guard value != 0 else { return "0" }
        let units = ["B", "kB", "MB", "GB", "TB", "PB", "EB"]
        var index = 0
        var divisor = 1.0
        // Use one unit for the axis, preserving distinct quarter-GB disk ticks.
        while index < units.count - 1 && upper >= 1000 * divisor && (signed || span >= divisor) {
            index += 1
            divisor *= 1000
        }
        let number = (abs(value) / divisor).formatted(.number.grouping(.never).precision(.fractionLength(0...digits)))
        return (value < 0 ? "−" : signed ? "+" : "") + number + " " + units[index]
    }
}

// Keep time labels, resolution and value ticks in the same typographic style.
struct TrendAxisText: ViewModifier {
    @Environment(\.interfaceScale) private var zoom

    func body(content: Content) -> some View {
        content
            .font(.system(size: zoom.points(TrendAxis.fontSize), weight: .regular).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .allowsTightening(true)
    }
}

struct TrendAxisGrid: View, Equatable {
    @Environment(\.interfaceScale) private var zoom
    let axis: TrendAxis?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.axis == rhs.axis }

    var body: some View {
        if let axis {
            GeometryReader { geometry in
                let inset = zoom.points(TrendAxis.verticalInset)
                let height = max(0, geometry.size.height - 2 * inset)
                let divisions = height >= zoom.points(72) ? 4 : 2
                let labels = axis.tickLabels(divisions: divisions, zoom: zoom)
                ForEach(0...divisions, id: \.self) { index in
                    let fraction = Double(index) / Double(divisions)
                    let y = inset + height * fraction
                    Path { path in
                        let edge = zoom.points(TrendTimeAxis.plotInset)
                        path.move(to: CGPoint(x: edge, y: y))
                        path.addLine(to: CGPoint(x: max(edge, geometry.size.width - edge), y: y))
                    }
                    .stroke(.secondary.opacity(index * 2 == divisions ? 0.38 : 0.18),
                            style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    let label = labels[index]
                    Text(verbatim: label)
                        .tracking(label.count >= 10 ? -zoom.points(0.65) : 0)
                        .modifier(TrendAxisText())
                        .minimumScaleFactor(0.55)
                        .frame(width: zoom.points(TrendAxis.labelWidth), alignment: .trailing)
                        .position(x: -zoom.points(TrendAxis.labelGap + TrendAxis.labelWidth / 2), y: y)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

extension TrendAxis {
    static func checkScaling() throws {
        func net(_ peak: Double) -> Request {
            Request(values: min(0, peak)...max(0, peak), signed: true)
        }
        let base = net(83_000_000).preferred
        let spike = net(-101_000_000).fitting(base)
        guard base.lower == -100_000_000, base.upper == 100_000_000, base.label(0) == "0",
              net(60_000_000).fitting(base) == base, net(60_000_000).contraction(from: base) == nil,
              spike.lower <= -101_000_000, spike.upper == -spike.lower,
              net(99_000_000).contraction(from: spike) == nil,
              net(83_000_000).contraction(from: spike) == base,
              net(0).preferred.span > 0, net(Double(Int64.min)).preferred.lower <= Double(Int64.min)
        else { throw SelfTest.Failure("Folder axis moved at zero, clipped a spike or contracted too soon") }
        let disk = Request(values: 475_340_000_000...475_360_000_000, signed: false).preferred
        let moved = Request(values: 475_370_000_000...475_400_000_000, signed: false)
        guard disk.lower >= 0, disk.span == 1_000_000_000, moved.fitting(disk) == disk else {
            throw SelfTest.Failure("Small disk writes moved the visible range")
        }
        for low in [0.0, 123_000_000, 478e9, 1.8e12, 100e12, 3e15] {
            for span in [0.0, 50e6, 750e6, 1e9, 10e9, 1e12] {
                let range = low...(low + span)
                let axis = Request(values: range, signed: false).preferred
                let labels = (0...4).map { axis.label(axis.lower + Double($0) * axis.span / 4) }
                guard axis.lower <= low, axis.upper >= range.upperBound, Set(labels).count == 5 else {
                    throw SelfTest.Failure("Disk axis clipped samples or repeated tick labels")
                }
            }
        }
        let custom = Request(values: -137e6...12e6, signed: true, initialMB: 137)
        let within = Request(values: -1e6...1e6, signed: true, initialMB: 137)
        let exceeded = Request(values: -137_000_001...0, signed: true, initialMB: 137)
        let expanded = exceeded.fitting(custom.preferred)
        let narrow = Request(values: 475.01e9...475.14e9, signed: false, initialMB: 137)
        let wider = Request(values: 475.01e9...475.15e9, signed: false, initialMB: 137)
        guard custom.preferred.lower == -137e6, custom.preferred.upper == 137e6,
              within.fitting(custom.preferred) == custom.preferred,
              within.contraction(from: custom.preferred) == nil,
              expanded.upper == 200e6, custom.contraction(from: expanded) == custom.preferred,
              net(1e6).fitting(custom.preferred).upper == 1e6,
              narrow.fitting(disk).span == 137e6, narrow.preferred.lower <= narrow.values.lowerBound,
              narrow.preferred.upper >= narrow.values.upperBound, wider.fitting(narrow.preferred).span > 137e6,
              narrow.contraction(from: wider.preferred) == narrow.preferred,
              TrendAxisRange.folder.validated(-1) == 100, TrendAxisRange.disk.validated(Int.max) == 1_000
        else { throw SelfTest.Failure("Manual axis range clipped, drifted or failed to recover") }
        for zoom in InterfaceScale.allCases {
            for divisions in [2, 4] {
                for mb in [1, 137, 500, 1000] {
                    let customDisk = Request(values: 475.01e9...475.01e9, signed: false, initialMB: mb).preferred
                    let labels = customDisk.tickLabels(divisions: divisions, zoom: zoom)
                    guard Set(labels).count == divisions + 1,
                          mb != 137 || labels.allSatisfy({ $0.count <= 9 }) else {
                        throw SelfTest.Failure("Custom axis tick precision does not fit or obscures adjacent ticks")
                    }
                }
            }
        }
        print("TREND_AXIS PASS (zero, round ticks, expansion, contraction, disk labels, custom bounds and automatic reset)")
    }
}
