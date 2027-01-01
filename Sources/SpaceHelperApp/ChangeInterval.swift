import Foundation

enum ChangeInterval: String, CaseIterable, Codable {
    case minute = "1分钟"
    case fiveMinutes = "5分钟"
    case fifteenMinutes = "15分钟"
    case thirtyMinutes = "30分钟"
    case hour = "1小时"
    case threeHours = "3小时"
    case sixHours = "6小时"
    case twelveHours = "12小时"
    case day = "24小时"
    case threeDays = "3天"
    case week = "7天"

    var label: String.LocalizationValue { String.LocalizationValue(rawValue) }

    var seconds: TimeInterval {
        switch self {
        case .minute: 60
        case .fiveMinutes: 5 * 60
        case .fifteenMinutes: 15 * 60
        case .thirtyMinutes: 30 * 60
        case .hour: 3600
        case .threeHours: 3 * 3600
        case .sixHours: 6 * 3600
        case .twelveHours: 12 * 3600
        case .day: 86400
        case .threeDays: 3 * 86400
        case .week: 604800
        }
    }
}
