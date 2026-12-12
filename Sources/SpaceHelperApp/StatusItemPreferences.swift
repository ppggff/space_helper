import AppKit

struct StatusItemPreferences: Codable, Equatable {
    enum Icon: String, Codable, CaseIterable {
        case treemap, disk

        var title: String.LocalizationValue {
            switch self {
            case .treemap: "空间分布"
            case .disk: "磁盘"
            }
        }
    }

    enum Display: Int, Codable, CaseIterable {
        case iconOnly, oneLine, twoLines

        var title: String.LocalizationValue {
            switch self {
            case .iconOnly: "仅图标"
            case .oneLine: "图标和一行数字"
            case .twoLines: "图标和两行数字"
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

        var widthSamples: [String] {
            switch self {
            case .diskUsage: ["100%"]
            case .diskAvailable, .diskUsed, .locationSize: ["999 MB", "9.9 MB", "999 EB"]
            case .locationRate: ["−999 MB/s", "+999 MB/s", "−9.9 MB/s", "−999 EB/s"]
            }
        }

        static func compactBytes(_ number: Double, rate: Bool = false) -> String {
            guard number.isFinite else { return "—" }
            let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
            var magnitude = abs(number)
            var unit = 0
            while magnitude >= 999.5, unit < units.count - 1 {
                magnitude /= 1_000
                unit += 1
            }
            let value = String(format: unit > 0 && magnitude < 9.95 ? "%.1f" : "%.0f", min(magnitude, 999))
            let sign = rate && abs(number) >= 0.5 ? (number < 0 ? "−" : "+") : ""
            return "\(sign)\(value) \(units[unit])\(rate ? "/s" : "")"
        }
    }

    var icon: Icon = .treemap
    var display: Display = .oneLine
    var first: Metric = .diskUsage
    var second: Metric = .locationRate
    var diskID: UUID?
    var locationID: UUID?

    var metrics: [Metric] {
        switch display {
        case .iconOnly: []
        case .oneLine: [first]
        case .twoLines: [first, second]
        }
    }
}
