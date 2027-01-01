import AppKit
import CoreText
import SwiftUI

struct StatusItemReadings: Equatable {
    var diskName: String?
    var total: Int64?
    var free: Int64 = 0
    var folderName: String?
    var size: Int64?
    var rate: Double?
    var rateWindowStart: Date?
    var folderQuality: ReadingQuality?
    var otherAlerts: [ReadingQuality.Notice] = []

    var alerts: [ReadingQuality.Notice] {
        (folderQuality?.notices.filter { $0.issue.warning } ?? []) + otherAlerts
    }

    var displayedRate: Double? {
        guard let quality = folderQuality else { return rate }
        return quality.blocksRate(completeSince: rateWindowStart) ? nil : rate
    }

    var usage: Int? {
        guard let total, total > 0 else { return nil }
        return Int((100 * Double(total - min(total, max(0, free))) / Double(total)).rounded())
    }

    func reading(_ metric: StatusItemPreferences.Metric) -> StatusItemPreferences.Reading {
        typealias Metric = StatusItemPreferences.Metric
        switch metric {
        case .diskUsage:
            guard let usage else { return .unavailable }
            return .init(number: String(usage), unit: "%")
        case .diskUsed, .diskAvailable:
            guard let total, total > 0 else { return .unavailable }
            let available = min(total, max(0, free))
            return Metric.compactBytes(Double(metric == .diskUsed ? total - available : available))
        case .locationSize:
            guard let size else { return .unavailable }
            return Metric.compactBytes(Double(size))
        case .locationRate:
            guard let rate = displayedRate else { return .unavailable }
            return Metric.compactBytes(rate, rate: true)
        }
    }

    func summary(in language: InterfaceLanguage) -> String {
        var lines: [String] = []
        if let diskName, let total, let usage {
            let available = min(total, max(0, free))
            lines.append("\(diskName) · \(language.text("磁盘已用")) \(language.bytes(total - available)) / \(language.bytes(total)) (\(usage)%)")
            lines.append("\(language.text("磁盘可用")) \(language.bytes(available))")
        } else {
            lines.append(diskName ?? language.text("磁盘未挂载"))
        }
        if let folderName {
            let amount = size.map(language.bytes) ?? "—"
            let speed = displayedRate.map(language.rate) ?? "—"
            lines.append("\(folderName) · \(language.text("位置总占用")) \(amount) · \(language.text("位置净速率")) \(speed)")
        }
        if let quality = folderQuality {
            lines.append([language.text(quality.basisLabel), quality.title(language)].joined(separator: " · "))
            lines += quality.notices.map { $0.text(language) }
        }
        lines += otherAlerts.map { $0.text(language) }
        return lines.joined(separator: "\n")
    }
}

// The live status item and the preference preview share one template at the
// actual menu bar size, independent of the main window's zoom setting.
struct StatusItemGraphic: Equatable {
    typealias Metric = StatusItemPreferences.Metric
    typealias Reading = StatusItemPreferences.Reading

    let icon: StatusItemPreferences.Icon
    let usage: Int?
    let metrics: [Metric]
    let values: [Reading]

    init(preferences: StatusItemPreferences, readings: StatusItemReadings) {
        metrics = preferences.metrics
        icon = preferences.selectedIcon == .hidden && metrics.isEmpty ? .tiles : preferences.selectedIcon
        usage = icon == .ring ? readings.usage : nil
        values = metrics.map(readings.reading)
    }

    struct Layout {
        let font: NSFont
        private let fullPercentFont: NSFont
        let textStart: CGFloat
        let alignTrailing: Bool
        let size: NSSize

        init(iconWidth: CGFloat, metrics: [Metric]) {
            let twoLines = metrics.count == 2
            let pointSize = twoLines ? 9.5 : NSFont.menuBarFont(ofSize: 0).pointSize
            let weight: NSFont.Weight = twoLines ? .medium : .regular
            let digits = NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: weight)
            // Only 100% needs three digits. Use the native condensed face
            // at the same point size instead of reserving a whole extra digit.
            let full = metrics == [.diskUsage]
                ? NSFont.systemFont(ofSize: pointSize, weight: weight, width: .condensed) : digits
            font = digits
            fullPercentFont = full
            textStart = iconWidth + (iconWidth == 0 || metrics.isEmpty ? 0 : 2)
            alignTrailing = twoLines || iconWidth == 0
            let widths = metrics.map { metric -> CGFloat in
                if metric == .diskUsage {
                    return max(Self.width("99", font: digits), Self.width("100", font: full))
                        + Self.width("%", font: digits)
                }
                let samples = metric == .locationRate ? ["−999", "+999", "−9.9", "+9.9"] : ["999", "9.9"]
                let value = samples.map { Self.width($0, font: digits) }.max() ?? 0
                let unit = metric.units.map { Self.width(Self.unitLabel($0), font: digits) }.max() ?? 0
                return value + 1 + unit
            }
            size = NSSize(width: textStart + ceil(widths.max() ?? 0), height: 22)
        }

        // The system font's fraction slash spans the cap height without
        // descending into the next row. Keep the original unit for speech.
        static func unitLabel(_ unit: String) -> String {
            unit.replacingOccurrences(of: "/s", with: "\u{2009}⁄\u{2009}s")
        }

        func numberFont(for reading: Reading) -> NSFont {
            reading.number == "100" && reading.unit == "%" ? fullPercentFont : font
        }

        func origins(for reading: Reading) -> (number: CGFloat, unit: CGFloat) {
            let digits = Self.width(reading.number, font: numberFont(for: reading))
            let gap: CGFloat = reading.unit.isEmpty || reading.unit == "%" ? 0 : 1
            if alignTrailing {
                let unit = size.width - Self.width(Self.unitLabel(reading.unit), font: font)
                return (unit - gap - digits, unit)
            }
            return (textStart, textStart + digits + gap)
        }

        static func width(_ string: String, font: NSFont) -> CGFloat {
            (string as NSString).size(withAttributes: [.font: font]).width
        }

        func draw(_ reading: Reading, center: CGFloat) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            let scale = max(1, abs(context.ctm.d))
            // Snap once per row. Numbers, letters and percent signs must all
            // use the same baseline, regardless of which metric is visible.
            let baseline = floor((center - font.capHeight / 2) * scale) / scale
            func drawColumn(_ string: String, font: NSFont, x: CGFloat) {
                guard !string.isEmpty else { return }
                let text = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: NSColor.black])
                let line = CTLineCreateWithAttributedString(text)
                let y = string == Reading.unavailable.number
                    ? ((center - CTLineGetBoundsWithOptions(line, .useGlyphPathBounds).midY) * scale).rounded() / scale
                    : baseline
                context.textPosition = CGPoint(x: (x * scale).rounded() / scale, y: y)
                CTLineDraw(line, context)
            }
            context.saveGState()
            context.textMatrix = .identity
            let origin = origins(for: reading)
            drawColumn(reading.number, font: numberFont(for: reading), x: origin.number)
            drawColumn(Self.unitLabel(reading.unit), font: font, x: origin.unit)
            context.restoreGState()
        }
    }

    private static let iconWidth: CGFloat = 16

    var layout: Layout {
        Layout(iconWidth: icon == .hidden ? 0 : Self.iconWidth, metrics: metrics)
    }

    // Only the outside corner follows the larger radius of the Dock artwork.
    private static func drawTile(_ rect: NSRect, topLeft: CGFloat = 1, bottomLeft: CGFloat = 1,
                                 bottomRight: CGFloat = 1) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: rect.minX + topLeft, y: rect.maxY))
        func corner(_ x: CGFloat, _ y: CGFloat, radius: CGFloat, start: CGFloat) {
            path.appendArc(withCenter: NSPoint(x: x, y: y), radius: radius,
                           startAngle: start, endAngle: start - 90, clockwise: true)
        }
        corner(rect.maxX - 1, rect.maxY - 1, radius: 1, start: 90)
        corner(rect.maxX - bottomRight, rect.minY + bottomRight, radius: bottomRight, start: 0)
        corner(rect.minX + bottomLeft, rect.minY + bottomLeft, radius: bottomLeft, start: -90)
        corner(rect.minX + topLeft, rect.maxY - topLeft, radius: topLeft, start: -180)
        path.close()
        path.fill()
    }

    @MainActor static func buttonWidth(for image: NSImage) -> CGFloat {
        max(NSStatusBar.system.thickness, image.size.width + 4)
    }

    private static let ringDiameter: CGFloat = 14

    @MainActor private static let treemap = AppResources.bundle.url(forResource: "MenuTreemap", withExtension: "pdf")
        .flatMap(NSImage.init(contentsOf:))

    @MainActor func image() -> NSImage {
        let layout = layout
        let source: NSImage? = switch icon {
        case .treemap: Self.treemap ?? NSImage(systemSymbolName: "square.grid.2x2.fill", accessibilityDescription: nil)
        case .disk: NSImage(systemSymbolName: "internaldrive", accessibilityDescription: nil)
        default: nil
        }
        // Monitoring details belong to the tooltip and the window. They
        // must not move the other items in the system menu bar.
        let image = NSImage(size: layout.size, flipped: false) { _ in
            NSColor.black.set()
            switch icon {
            case .tiles:
                Self.drawTile(NSRect(x: 1, y: 10, width: 8, height: 8), topLeft: 3)
                Self.drawTile(NSRect(x: 1, y: 4, width: 8, height: 4.5), bottomLeft: 3)
                Self.drawTile(NSRect(x: 10.5, y: 4, width: 4.5, height: 8), bottomRight: 3)
                NSBezierPath(ovalIn: NSRect(x: 10.5, y: 13.5, width: 4.5, height: 4.5)).fill()
            case .compact:
                for rect in [NSRect(x: 0.5, y: 4.5, width: 8.5, height: 13),
                             NSRect(x: 10.5, y: 12, width: 5, height: 5.5),
                             NSRect(x: 10.5, y: 4.5, width: 5, height: 6)] {
                    NSBezierPath(roundedRect: rect, xRadius: 1.25, yRadius: 1.25).fill()
                }
            case .ring:
                let center = NSPoint(x: Self.iconWidth / 2, y: layout.size.height / 2)
                let stroke: CGFloat = 2
                let radius = (Self.ringDiameter - stroke) / 2
                let ring = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                                       width: 2 * radius, height: 2 * radius))
                ring.lineWidth = stroke
                NSColor.black.withAlphaComponent(0.28).setStroke()
                ring.stroke()
                NSColor.black.set()
                if let usage {
                    if usage == 100 {
                        ring.stroke()
                    } else if usage > 0 {
                        let arc = NSBezierPath()
                        arc.lineWidth = ring.lineWidth
                        arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                                      endAngle: 90 - CGFloat(usage) * 3.6, clockwise: true)
                        arc.stroke()
                    }
                } else {
                    NSRect(x: center.x - 3, y: center.y - 1, width: 6, height: 2).fill()
                }
            case .treemap, .disk:
                if let source {
                    // Center the artwork including the PDF and symbol's transparent margins.
                    let width: CGFloat = icon == .treemap ? 18 : 19
                    let height = icon == .treemap ? 16 : min(18, width * source.size.height / max(1, source.size.width))
                    source.draw(in: NSRect(x: (Self.iconWidth - width) / 2, y: (layout.size.height - height) / 2,
                                           width: width, height: height))
                }
            case .hidden: break
            }
            for (row, value) in values.enumerated() {
                let offset: CGFloat = values.count == 1 ? 0 : (row == 0 ? 5 : -5)
                layout.draw(value, center: layout.size.height / 2 + offset)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

struct StatusItemPreview: View, Equatable {
    let graphic: StatusItemGraphic

    var body: some View {
        let image = graphic.image()
        Image(nsImage: image)
            .renderingMode(.template)
            .fixedSize()
            .frame(width: StatusItemGraphic.buttonWidth(for: image))
            .padding(.vertical, 3)
            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
    }
}

extension StatusItemGraphic {
    @MainActor static func checkLayout() throws {
        guard !StatusItemController.requestsMenu(.leftMouseUp, modifiers: []),
              StatusItemController.requestsMenu(.rightMouseUp, modifiers: []),
              StatusItemController.requestsMenu(.leftMouseUp, modifiers: .control) else {
            throw SelfTest.Failure("Unexpected menu bar click action")
        }
        guard StatusItemPreferences().selectedIcon == .tiles else {
            throw SelfTest.Failure("Unexpected default menu bar icon")
        }
        let legacy = Data(#"{"first":"diskUsage","icon":"disk","display":1,"second":"locationRate"}"#.utf8)
        var preferences = try JSONDecoder().decode(StatusItemPreferences.self, from: legacy)
        guard preferences.isVisible, preferences.selectedIcon == .disk, preferences.metrics == [.diskUsage] else {
            throw SelfTest.Failure("Legacy menu bar settings did not load")
        }
        preferences.display = .iconOnly
        preferences.selectedIcon = .hidden
        guard preferences.metrics == [.diskUsage] else { throw SelfTest.Failure("Empty menu bar item") }
        preferences.display = .iconOnly
        preferences.selectedIcon = .ring
        let restored = try JSONDecoder().decode(StatusItemPreferences.self, from: JSONEncoder().encode(preferences))
        guard restored == preferences, restored.usesDisk, restored.metrics.isEmpty else {
            throw SelfTest.Failure("Ring-only display lost its disk source")
        }
        preferences.isVisible = false
        var hidden = try JSONDecoder().decode(StatusItemPreferences.self, from: JSONEncoder().encode(preferences))
        guard !hidden.isVisible else { throw SelfTest.Failure("Menu bar visibility was not saved") }
        hidden.isVisible = true
        guard hidden == restored else { throw SelfTest.Failure("Hiding the menu bar item changed its configuration") }
        preferences = restored
        let empty = StatusItemReadings()
        let sample = StatusItemReadings(total: 500, free: 40, size: 999_000_000, rate: -999_000_000)
        guard sample.usage == 92, empty.usage == nil,
              sample.reading(.locationRate) == Reading(number: "−999", unit: "MB/s"),
              Metric.compactBytes(999_500) == Reading(number: "1.0", unit: "MB"),
              Metric.compactBytes(0, rate: true) == Reading(number: "0", unit: "B/s") else {
            throw SelfTest.Failure("Unexpected menu bar readings")
        }
        for icon in StatusItemPreferences.Icon.allCases {
            preferences.selectedIcon = icon
            let saved = try JSONEncoder().encode(preferences)
            guard try JSONDecoder().decode(StatusItemPreferences.self, from: saved).selectedIcon == icon else {
                throw SelfTest.Failure("Menu bar icon did not persist: \(icon)")
            }
            for display in StatusItemPreferences.Display.allCases where display != .iconOnly || icon != .hidden {
                preferences.display = display
                for metric in Metric.allCases {
                    preferences.first = metric
                    preferences.second = metric == .diskUsage ? .diskAvailable : .locationRate
                    let graphic = Self(preferences: preferences, readings: sample)
                    let layout = graphic.layout
                    let offline = Self(preferences: preferences, readings: empty).layout
                    let expectedStart: CGFloat = icon == .hidden ? 0 : (display == .iconOnly ? 16 : 18)
                    guard layout.textStart == expectedStart, layout.size.width > 0, layout.size == offline.size,
                          graphic.image().size == layout.size,
                          display != .oneLine || layout.font.pointSize == NSFont.menuBarFont(ofSize: 0).pointSize else {
                        throw SelfTest.Failure("Menu bar size changed for \(icon), \(display), \(metric)")
                    }
                    for row in graphic.metrics {
                        let numbers = row == .locationRate ? ["0", "+1.2", "−999", "+999"] : ["9", "92", "100"]
                        let readings = row.units.flatMap { unit in numbers.map { Reading(number: $0, unit: unit) } }
                        for value in readings + [.unavailable] {
                            let origin = layout.origins(for: value)
                            let end = origin.unit + Layout.width(Layout.unitLabel(value.unit), font: layout.font)
                            guard origin.number >= layout.textStart - 0.001, end <= layout.size.width + 0.001,
                                  display != .twoLines || abs(end - layout.size.width) < 0.001,
                                  display != .oneLine || icon == .hidden || origin.number == layout.textStart else {
                                throw SelfTest.Failure("Menu bar alignment failed for \(icon), \(display), \(value)")
                            }
                        }
                    }
                }
            }
        }
        preferences.selectedIcon = .ring
        preferences.display = .oneLine
        preferences.first = .diskUsage
        let normal = Self(preferences: preferences, readings: sample)
        let full = Self(preferences: preferences, readings: StatusItemReadings(total: 500, free: 0))
        let layout = normal.layout
        guard buttonWidth(for: normal.image()) == buttonWidth(for: full.image()),
              layout.numberFont(for: full.values[0]).pointSize == layout.font.pointSize,
              layout.size.width - layout.textStart < Layout.width("100%", font: layout.font) else {
            throw SelfTest.Failure("Single-line usage should fit 100% without reserving an extra full digit")
        }
        preferences.second = .locationRate
        for icon in StatusItemPreferences.Icon.allCases where icon != .hidden {
            preferences.selectedIcon = icon
            for display in [StatusItemPreferences.Display.oneLine, .twoLines] {
                preferences.display = display
                let graphic = Self(preferences: preferences, readings: sample)
                for scale in [1, 2] { try graphic.checkVerticalAlignment(scale: scale) }
            }
        }
        print("STATUS_ITEM_LAYOUT PASS (native font, compact 100%, right-aligned pairs, shared baselines, 1x/2x centering, click routing, legacy settings)")
    }

    @MainActor private func checkVerticalAlignment(scale: Int) throws {
        let image = image()
        let width = Int(image.size.width) * scale
        let height = Int(image.size.height) * scale
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw SelfTest.Failure("Could not allocate menu bar layout probe")
        }
        bitmap.size = image.size
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw SelfTest.Failure("Could not draw menu bar layout probe")
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        image.draw(in: NSRect(origin: .zero, size: image.size), from: .zero, operation: .copy, fraction: 1)

        // Odd glyph heights can leave a spare pixel on one side. Validate
        // the actual ink in each row, not just the combined bounding box.
        func ink(_ columns: Range<Int>, in rows: Range<Int>) throws -> ClosedRange<Int> {
            let visible = rows.filter { y in
                columns.contains { x in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.4 }
            }
            guard let first = visible.first, let last = visible.last else {
                throw SelfTest.Failure("Missing menu bar content at \(scale)x")
            }
            return first...last
        }
        let layout = layout
        let split = Int(layout.textStart) * scale
        for columns in [0..<split, split..<width] {
            let bounds = try ink(columns, in: 0..<height)
            guard abs(bounds.lowerBound - (height - bounds.upperBound - 1)) <= 2 else {
                throw SelfTest.Failure("Off-center menu bar image at \(scale)x, \(metrics.count) line(s)")
            }
        }
        let rowHeight = height / values.count
        for (index, value) in values.enumerated() {
            let rows = (index * rowHeight)..<((index + 1) * rowHeight)
            let unit = Int((layout.origins(for: value).unit * CGFloat(scale)).rounded())
            let digits = try ink(split..<unit, in: rows)
            let letters = try ink(unit..<width, in: rows)
            guard abs(digits.lowerBound - letters.lowerBound) <= 1,
                  abs(digits.upperBound - letters.upperBound) <= 1 else {
                throw SelfTest.Failure("Menu bar digits and units do not align at \(scale)x")
            }
        }
    }
}
