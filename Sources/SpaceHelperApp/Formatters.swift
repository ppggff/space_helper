import Foundation
import os

// A change in the panel total can redraw every percentage while most row
// sizes stay the same. Keep exact values separate for each display locale.
private final class ByteCountLabels: Sendable {
    private let labels = OSAllocatedUnfairLock(initialState: [Int64: String]())
    private let locale: Locale

    init(locale: Locale) { self.locale = locale }

    func label(for bytes: Int64) -> String {
        if let cached = labels.withLock({ $0[bytes] }) { return cached }
        let label = bytes.formatted(.byteCount(style: .file, spellsOutZero: false).locale(locale))
        labels.withLock {
            if $0.count >= 512 { $0.removeAll(keepingCapacity: true) }
            $0[bytes] = label
        }
        return label
    }
}

extension InterfaceLanguage {
    private static let englishByteLabels = ByteCountLabels(locale: InterfaceLanguage.english.locale)
    private static let chineseByteLabels = ByteCountLabels(locale: InterfaceLanguage.simplifiedChinese.locale)

    func bytes(_ value: Int64) -> String {
        let labels = self == .english ? Self.englishByteLabels : Self.chineseByteLabels
        return labels.label(for: max(0, value))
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
