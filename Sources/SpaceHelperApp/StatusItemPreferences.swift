import AppKit

struct StatusItemPreferences: Codable, Equatable {
    enum Icon: String, Codable, CaseIterable {
        case tiles, treemap, compact, disk, ring, hidden

        var title: String.LocalizationValue {
            switch self {
            case .tiles: "方块与圆点"
            case .treemap: "空间分布"
            case .compact: "精简分区"
            case .disk: "磁盘"
            case .ring: "动态容量环"
            case .hidden: "无图标"
            }
        }
    }

    enum Display: Int, Codable, CaseIterable {
        case iconOnly, oneLine, twoLines

        var title: String.LocalizationValue {
            switch self {
            case .iconOnly: "仅图标"
            case .oneLine: "一行数字"
            case .twoLines: "两行数字"
            }
        }
    }

    enum Metric: String, Codable, CaseIterable {
        case diskUsage, diskAvailable, diskUsed, locationSize, locationRate

        var title: String.LocalizationValue {
            switch self {
            case .diskUsage: "磁盘使用率"
            case .diskAvailable: "磁盘可用"
            case .diskUsed: "磁盘已用"
            case .locationSize: "位置总占用"
            case .locationRate: "位置净速率"
            }
        }

        var showsDisk: Bool {
            switch self {
            case .diskUsage, .diskAvailable, .diskUsed: true
            case .locationSize, .locationRate: false
            }
        }

        var units: [String] {
            switch self {
            case .diskUsage: ["%"]
            case .locationRate: Self.byteUnits.map { $0 + "/s" }
            default: Self.byteUnits
            }
        }

        private static let byteUnits = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]

        static func compactBytes(_ number: Double, rate: Bool = false) -> Reading {
            guard number.isFinite else { return .unavailable }
            var magnitude = abs(number)
            var unit = 0
            while magnitude >= 999.5, unit < byteUnits.count - 1 {
                magnitude /= 1_000
                unit += 1
            }
            let value = String(format: unit > 0 && magnitude < 9.95 ? "%.1f" : "%.0f", min(magnitude, 999))
            let sign = rate && abs(number) >= 0.5 ? (number < 0 ? "−" : "+") : ""
            return Reading(number: sign + value, unit: byteUnits[unit] + (rate ? "/s" : ""))
        }
    }

    struct Reading: Equatable {
        let number: String
        let unit: String
        static let unavailable = Reading(number: "—", unit: "")
    }

    // Missing in older settings. Keep the user's icon and readings while hidden.
    private var hidden: Bool?
    var isVisible: Bool {
        get { hidden != true }
        set { hidden = newValue ? nil : true }
    }

    // Keep the original icon and display fields readable by older builds.
    private var icon: Icon = .treemap
    private var iconStyle: Icon?
    // A separate optional flag keeps both legacy enum fields decodable on rollback.
    private var tiles: Bool? = true
    var selectedIcon: Icon {
        get { tiles == true ? .tiles : (iconStyle ?? icon) }
        set {
            tiles = newValue == .tiles ? true : nil
            switch newValue {
            case .tiles:
                icon = .treemap
                iconStyle = nil
            case .treemap, .disk:
                icon = newValue
                iconStyle = nil
            case .hidden:
                if display == .iconOnly { display = .oneLine }
                iconStyle = newValue
            case .ring, .compact:
                iconStyle = newValue
            }
        }
    }

    var display: Display = .oneLine {
        didSet {
            if display == .iconOnly && selectedIcon == .hidden { iconStyle = nil }
        }
    }
    var first: Metric = .diskUsage
    var second: Metric = .locationRate
    var diskID: UUID?
    var locationID: UUID?

    var usesDisk: Bool { selectedIcon == .ring || metrics.contains(where: \.showsDisk) }

    var metrics: [Metric] {
        switch display {
        case .iconOnly: []
        case .oneLine: [first]
        case .twoLines: [first, second]
        }
    }
}
