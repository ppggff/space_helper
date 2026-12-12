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

enum RapidChangeThreshold: Int, CaseIterable {
    case mb250 = 250, mb500 = 500, gb1 = 1_000, gb2 = 2_000

    var bytes: UInt64 { UInt64(rawValue) * 1_000_000 }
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
    @ObservedObject var model: IndexViewModel
    @Binding var threshold: RapidChangeThreshold
    @Binding var direction: RapidChangeDirection

    var body: some View {
        HStack(spacing: zoom.points(6)) {
            Text(language.text("门槛"))
            Picker(language.text("净变化门槛"), selection: $threshold) {
                ForEach(RapidChangeThreshold.allCases, id: \.self) { threshold in
                    Text(language.bytes(Int64(threshold.bytes))).tag(threshold)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(zoom.smallControl)
            .accessibilityIdentifier("rapid-change-threshold")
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
