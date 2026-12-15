import SwiftUI
import SpaceHelperCore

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

struct RapidChangePage: Codable, Sendable, Equatable {
    let rows: [SearchResult]
    let changes: [String: Int64]
    var other: Set<String> = []
    var net: Int64 = 0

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
            } else if other.contains(lhs.id) != other.contains(rhs.id) {
                return !other.contains(lhs.id)
            } else {
                let order = comparator.compare(lhs, rhs)
                if order != .orderedSame { return order == .orderedAscending }
            }
            return lhs.id < rhs.id
        }
        return Self(rows: sorted, changes: changes, other: other, net: net)
    }
}

struct RapidChangeList<Content: View>: View {
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    let model: IndexViewModel
    let threshold: RapidChangeThreshold
    let direction: RapidChangeDirection
    @Binding var sort: RapidChangeSort
    @ViewBuilder let content: (RapidChangePage) -> Content

    @State private var page: RapidChangePage?
    @State private var failed = false

    @State private var refresh: AsyncStream<Void>.Continuation?

    var body: some View {
        Group {
            if let page {
                VStack(alignment: .leading, spacing: zoom.points(3)) {
                    content(page)
                    let listed = page.listed
                    let balance = page.net - listed
                    if balance != 0 || !page.other.isEmpty {
                        Text(language.text("已列净额 \(listed == 0 ? language.bytes(0) : language.signedBytes(listed)) · 未列净额 \(balance == 0 ? language.bytes(0) : language.signedBytes(balance))"))
                            .font(zoom.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .help(language.text("未列净额包括方向或门槛不符的变化、当前目录下的文件以及无法单独定位的记录。"))
                    }
                }
            } else if failed {
                Text(language.text("暂时无法读取快速变化")).font(zoom.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(zoom.smallControl)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: sort) { _, value in page = page?.ordered(by: value) }
        .onChange(of: model.lastReportDate) { refresh?.yield(()) }
        .task(id: model.windowVisible) {
            guard model.windowVisible else { return }
            // Keep at most one pending refresh while a slow background query completes.
            let (updates, trigger) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            refresh = trigger
            defer { trigger.finish() }
            trigger.yield(())
            for await _ in updates {
                guard !Task.isCancelled else { return }
                do {
                    let result = try await model.rapidPage(directory: model.currentDirectoryPath,
                                                           interval: model.changeInterval.seconds,
                                                           threshold: threshold, direction: direction)
                    guard !Task.isCancelled else { return }
                    let ordered = result.ordered(by: sort)
                    if page != ordered { page = ordered }
                    failed = false
                } catch {
                    guard !Task.isCancelled else { return }
                    page = nil
                    failed = true
                }
            }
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
