import SwiftUI
import SpaceHelperCore

enum DirectoryTableMode: String, Codable {
    case contents, rapidChanges

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = value == "analysis" ? .rapidChanges : Self(rawValue: value) ?? .contents
    }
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

    var bytes: UInt64 { UInt64(rawValue) * 1_000_000 }

    func includes(_ delta: Int64, direction: RapidChangeDirection) -> Bool {
        direction.includes(delta) && delta.magnitude >= bytes
    }
}

enum RapidDepth: Int, Codable, CaseIterable, Sendable {
    case deepest = -1, smart = 0, one, two, three, four, five, six, seven, eight, nine, ten, eleven, twelve

    var limit: Int? { rawValue > 0 ? rawValue : nil }

    func label(_ language: InterfaceLanguage) -> String {
        switch self {
        case .smart: language.text("智能")
        case .deepest: language.text("最深")
        default: language.text("\(rawValue) 层")
        }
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

// A temporary detour belongs to one monitored location. Never persist it
// in the dashboard defaults or add a synthetic breadcrumb for it.
struct RapidFileVisit {
    let directory: String
    let interval: ChangeInterval
    let threshold: RapidChangeThreshold
    let direction: RapidChangeDirection
    let depth: RapidDepth
    let sort: RapidChangeSort
    let topRow: String?
    let openedRow: String
    var rowFraction: CGFloat = 0
}

extension SearchResult {
    func rapidGrowthNeedsReview(_ delta: Int64) -> Bool {
        guard delta > 0, let totals else { return false }
        return delta > totals.allocatedSize
    }
}

struct RapidChangePage: Codable, Sendable, Equatable {
    var rows: [SearchResult]
    let changes: [String: Int64]
    var other: Set<String> = []
    var net: Int64 = 0

    var growth: Int64 { rows.reduce(0) { $0 + max(0, changes[$1.id] ?? 0) } }
    var shrinkage: Int64 { rows.reduce(0) { $0 + min(0, changes[$1.id] ?? 0) } }

    var listed: Int64 { rows.reduce(0) { $0 + (changes[$1.id] ?? 0) } }

    func ordered(by sort: RapidChangeSort) -> Self {
        let comparator = sort.field.comparator(ascending: sort.ascending)
        let sorted = rows.sorted { lhs, rhs in
            if sort.field == .change {
                let a = (changes[lhs.id] ?? 0).magnitude, b = (changes[rhs.id] ?? 0).magnitude
                if a != b { return sort.ascending ? a < b : a > b }
            } else if sort.field == .name {
                // The visible column is the relative path, with a common base.
                let order = lhs.id.localizedStandardCompare(rhs.id)
                if order != .orderedSame { return sort.ascending ? order == .orderedAscending : order == .orderedDescending }
            } else if (other.contains(lhs.id) && lhs.totals == nil) != (other.contains(rhs.id) && rhs.totals == nil) {
                return !(other.contains(lhs.id) && lhs.totals == nil)
            } else {
                let order = comparator.compare(lhs, rhs)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return lhs.id < rhs.id
        }
        var result = self
        result.rows = sorted
        return result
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
            ViewThatFits(in: .horizontal) {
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
                .fixedSize()
                Menu {
                    ForEach(RapidChangeDirection.allCases, id: \.self) { choice in
                        Button(language.text(choice.label)) { direction = choice }
                    }
                } label: {
                    Text(language.text(direction.label))
                }
                .controlSize(zoom.smallControl)
                .fixedSize()
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            if model.pastCoverageIncomplete || !model.uncoveredPaths.isEmpty || model.activityGap || model.activityLimited {
                ViewThatFits(in: .horizontal) {
                    Text(language.text("部分记录")).fixedSize()
                    Image(systemName: "info.circle").help(language.text("部分记录"))
                }
            }
        }
        .font(zoom.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.vertical, zoom.points(2))
    }
}
