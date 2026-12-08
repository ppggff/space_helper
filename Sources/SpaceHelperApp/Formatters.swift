import Foundation

extension InterfaceLanguage {
    func bytes(_ value: Int64) -> String {
        max(0, value).formatted(.byteCount(style: .file, spellsOutZero: false).locale(locale))
    }

    func signedBytes(_ value: Int64) -> String {
        guard value != 0 else { return "—" }
        let sign = value > 0 ? "+" : "−"
        return sign + bytes(abs(value))
    }

    func rate(_ bytesPerSecond: Double) -> String {
        let value = Int64(bytesPerSecond.rounded())
        return value == 0 ? "0 B/s" : signedBytes(value) + "/s"
    }
}

enum UIFormat {
    static func milliseconds(_ value: Double) -> String {
        value >= 1000 ? String(format: "%.2f s", value / 1000) : String(format: "%.1f ms", value)
    }

    static func percent(_ value: Double) -> String {
        String(format: "%.0f%%", value * 100)
    }
}
