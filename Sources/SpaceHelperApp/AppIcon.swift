import AppKit

enum AppIcon: String, CaseIterable {
    case ember, graphite, silver, signal, treemap

    var title: String.LocalizationValue {
        switch self {
        case .ember: "赤陶日光"
        case .graphite: "石墨黑"
        case .silver: "雾银白"
        case .signal: "极夜蓝"
        case .treemap: "经典"
        }
    }

    @MainActor private static let images = Dictionary(uniqueKeysWithValues: allCases.compactMap { icon -> (AppIcon, NSImage)? in
        guard let url = AppResources.bundle.url(forResource: "Space" + icon.rawValue.capitalized, withExtension: "icns"),
              let image = NSImage(contentsOf: url) else { return nil }
        return (icon, image)
    })

    @MainActor var image: NSImage? { Self.images[self] }
}
