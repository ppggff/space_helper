import SwiftUI

enum DirectoryTableMode: String, Codable {
    case contents, rapidChanges
}

struct RapidChangeSort: Codable, Equatable {
    var field = DirectorySort.change
    var ascending = false

    mutating func select(_ field: DirectorySort) {
        ascending = self.field == field ? !ascending : field == .name
        self.field = field
    }
}

struct RapidChangeThreshold: RawRepresentable, Equatable {
    static let presets = [100, 250, 500, 1_000, 2_000]
    static let mb500 = Self(rawValue: 500)!
    let rawValue: Int

    init?(rawValue: Int) {
        guard MinimumMegabytes.range.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    func includes(_ delta: Int64, direction: RapidChangeDirection) -> Bool {
        direction.includes(delta) && delta.magnitude >= UInt64(rawValue) * 1_000_000
    }
}

enum RapidChangeDirection: String, CaseIterable, Codable {
    case growth, all, shrinkage

    var label: String.LocalizationValue {
        switch self {
        case .growth: "增长"
        case .all: "全部"
        case .shrinkage: "缩小"
        }
    }

    func includes(_ delta: Int64) -> Bool {
        switch self {
        case .growth: delta > 0
        case .all: delta != 0
        case .shrinkage: delta < 0
        }
    }
}

struct RapidChangeFilters: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    @Binding var threshold: RapidChangeThreshold
    @Binding var direction: RapidChangeDirection

    var body: some View {
        HStack(spacing: zoom.points(6)) {
            MinimumSizePicker(purpose: .rapidChanges, minimumMB: Binding(
                get: { threshold.rawValue },
                set: { if let value = RapidChangeThreshold(rawValue: $0) { threshold = value } }
            ))
            HStack(spacing: zoom.points(3)) {
                ForEach(RapidChangeDirection.allCases, id: \.self) { choice in
                    let selected = direction == choice
                    Button {
                        direction = choice
                    } label: {
                        Text(language.text(choice.label))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .padding(.horizontal, zoom.points(6))
                            .frame(minHeight: zoom.points(20))
                            .background(Color.primary.opacity(selected ? 0.08 : 0),
                                        in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(BrowseButtonStyle(tint: .primary))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Spacer(minLength: 0)
            if model.pastCoverageIncomplete || !model.uncoveredPaths.isEmpty || model.activityGap || model.activityLimited {
                Text(language.text("部分记录"))
            }
        }
        .font(zoom.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.vertical, zoom.points(2))
    }
}
