import SwiftUI
import SpaceHelperCore

enum DirectoryTableMode: String, Codable {
    case contents, rapidChanges, analysis
}

struct RapidChangeSort: Codable, Equatable, Sendable {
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
    var mode = DirectoryTableMode.rapidChanges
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

    func ordered(by sort: RapidChangeSort, allocation: AllocationMeasure = .estimated) -> Self {
        let comparator = sort.field.comparator(ascending: sort.ascending, allocation: allocation)
        let sorted = rows.sorted { lhs, rhs in
            if sort.field == .change {
                return sort.changePrecedes(changes[lhs.id] ?? 0, changes[rhs.id] ?? 0, lhs.id, rhs.id)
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

struct RapidChangeTotals: Equatable {
    let growth, shrinkage, net: Int64

    init(_ page: RapidChangePage) {
        growth = page.growth
        shrinkage = page.shrinkage
        net = page.net
    }

    var listed: Int64 { growth + shrinkage }
}

struct RapidChangeList<Content: View>: View {
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    let model: IndexViewModel
    let threshold: RapidChangeThreshold
    let direction: RapidChangeDirection
    let depth: RapidDepth
    @Binding var sort: RapidChangeSort
    @Binding var totals: RapidChangeTotals?
    var historical = false
    var counting: DiskScope?
    @ViewBuilder let content: (RapidChangePage?) -> Content

    private struct Ordering: Equatable, Sendable {
        let page: RapidChangePage
        let sort: RapidChangeSort
        let allocation: AllocationMeasure
    }

    @State private var rawPage: RapidChangePage?
    @State private var page: RapidChangePage?
    @State private var failed = false

    @State private var exposed = false

    private func updateExposure() {
        exposed = !NSApp.isHidden && NSApp.windows.contains {
            $0.identifier?.rawValue == "main" && $0.isVisible && !$0.isMiniaturized &&
                $0.occlusionState.contains(.visible)
        }
    }

    var body: some View {
        let ordering = rawPage.map { Ordering(page: $0, sort: sort, allocation: model.allocationMeasure) }
        Group {
            if historical || page != nil {
                content(historical ? nil : page)
            } else if failed {
                Text(language.text("暂时无法读取快速变化")).font(zoom.caption).foregroundStyle(.secondary)
            } else {
                content(nil)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: page.map(RapidChangeTotals.init), initial: true) { _, value in totals = value }
        .task(id: ordering) {
            guard let ordering else { return }
            let work = Task.detached(priority: .userInitiated) { ordering.page.ordered(by: ordering.sort, allocation: ordering.allocation) }
            let ordered = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { page = ordered }
        }
        .onAppear { updateExposure() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            if (note.object as? NSWindow)?.identifier?.rawValue == "main" { updateExposure() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in exposed = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in updateExposure() }
        .onChange(of: model.windowVisible) { updateExposure() }
        .task(id: model.windowVisible && exposed && !historical) {
            guard model.windowVisible, exposed, !historical else { return }
            failed = false
            // The view identity includes path, interval and filters. Query those
            // immediately, then allow a quiet period even after a slow read.
            let directory = model.currentDirectoryPath
            let interval = model.changeInterval.seconds
            while !Task.isCancelled && model.windowVisible && exposed {
                do {
                    let result = try await (counting?.queries ?? model.queries).rapidPage(directory: directory, interval: interval,
                                                           threshold: threshold, direction: direction, depth: depth)
                    guard !Task.isCancelled else { return }
                    if rawPage != result { rawPage = result }
                    failed = false
                } catch is IndexOpening {
                    failed = false
                    do { try await Task.sleep(for: IndexOpening.retryDelay) } catch { return }
                    continue
                } catch {
                    guard !Task.isCancelled else { return }
                    rawPage = nil
                    page = nil
                    failed = true
                }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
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
    var totals: RapidChangeTotals?
    var compact = false
    var partialHistory: Bool?
    var counting: DiskScope?

    private func amount(_ value: Int64) -> String {
        value == 0 ? language.bytes(0) : language.signedBytes(value)
    }

    private func summary(_ totals: RapidChangeTotals) -> some View {
        let changes = language.text("已列增长 \(amount(totals.growth)) · 缩小 \(amount(totals.shrinkage))")
        let balance = language.text("已列净额 \(amount(totals.listed)) · 未列净额 \(amount(totals.net - totals.listed))")
        return ViewThatFits(in: .horizontal) {
            Text(changes + " · " + balance).fixedSize()
            VStack(alignment: compact ? .leading : .trailing, spacing: zoom.points(1)) {
                Text(changes)
                Text(balance)
            }
            .minimumScaleFactor(0.8)
        }
        .monospacedDigit()
        .help(language.text("未列净额包括未通过筛选的变化和无法单独定位的记录。"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(3)) {
            if compact, let totals { summary(totals) }
            controls
        }
        .font(zoom.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.vertical, zoom.points(2))
    }

    private var partialRecords: Bool {
        let sum = counting ?? DiskScope(model: model, others: [])
        return sum.isIncomplete || !model.uncoveredPaths.isEmpty || sum.hasGap || sum.isLimited
    }

    private var controls: some View {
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
            if partialHistory ?? (partialRecords) {
                ViewThatFits(in: .horizontal) {
                    Text(language.text("部分记录")).fixedSize()
                    Image(systemName: "info.circle").help(language.text("部分记录"))
                }
            }
            if !compact, let totals { summary(totals) }
        }
    }
}
