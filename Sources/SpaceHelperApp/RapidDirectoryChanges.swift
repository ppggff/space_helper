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

struct RapidChangePage: Codable, Sendable, Equatable {
    var rows: [SearchResult]
    let changes: [String: Int64]
    var other: Set<String> = []
    var net: Int64 = 0
    var summaries: Set<String>? = nil
    var breakdown: DirectoryActivityWindow.Breakdown? = nil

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

struct RapidChangeList<Content: View>: View {
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    let model: IndexViewModel
    let threshold: RapidChangeThreshold
    let direction: RapidChangeDirection
    let depth: RapidDepth
    @Binding var sort: RapidChangeSort
    @Binding var selection: SearchResult?
    @State private var breakdown: DirectoryActivityWindow.Breakdown?
    private struct Query: Equatable {
        let visible: Bool
        let path: String?
    }
    @ViewBuilder let content: (RapidChangePage) -> Content

    private func amount(_ value: Int64) -> String {
        value == 0 ? language.bytes(0) : language.signedBytes(value)
    }

    @State private var page: RapidChangePage?
    @State private var failed = false

    @State private var refresh: AsyncStream<Void>.Continuation?

    var body: some View {
        Group {
            if let page {
                VStack(alignment: .leading, spacing: zoom.points(3)) {
                    content(page)
                    let up = page.growth
                    let down = page.shrinkage
                    let listed = up + down
                    let totals = language.text("已列增长 \(amount(up)) · 缩小 \(amount(down))")
                    let balance = language.text("已列净额 \(amount(listed)) · 未列净额 \(amount(page.net - listed))")
                    ViewThatFits(in: .horizontal) {
                        Text(totals + " · " + balance).fixedSize()
                        VStack(alignment: .leading, spacing: zoom.points(1)) {
                            Text(totals)
                            Text(balance)
                        }
                        .lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .font(zoom.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .help(language.text("未列净额包括未通过筛选的变化和无法单独定位的记录。"))
                }
            } else if failed {
                Text(language.text("暂时无法读取快速变化")).font(zoom.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(zoom.smallControl)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(selection == nil ? 1 : 0)
        .allowsHitTesting(selection == nil)
        .accessibilityHidden(selection != nil)
        .overlay(alignment: .topLeading) {
            if let selection {
                RapidDetailView(model: model, path: selection.id, detail: breakdown, failed: failed) {
                    self.selection = nil
                    breakdown = nil
                }
            }
        }
        .onChange(of: sort) { _, value in page = page?.ordered(by: value) }
        .onChange(of: model.lastReportDate) { refresh?.yield(()) }
        .task(id: Query(visible: model.windowVisible, path: selection?.id)) {
            guard model.windowVisible else { return }
            let detailPath = selection?.id
            failed = false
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
                                                           threshold: threshold, direction: direction, depth: depth,
                                                           detailPath: detailPath)
                    guard !Task.isCancelled else { return }
                    if detailPath != nil {
                        if breakdown != result.breakdown { breakdown = result.breakdown }
                        failed = result.breakdown == nil
                    } else {
                        let ordered = result.ordered(by: sort)
                        if page != ordered { page = ordered }
                        failed = false
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    if detailPath == nil { page = nil } else { breakdown = nil }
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
    @Binding var depth: RapidDepth

    private func depthButton(_ item: RapidDepth) -> some View {
        Button { depth = item } label: {
            if depth == item {
                Label(item.label(language), systemImage: "checkmark")
            } else {
                Text(item.label(language))
            }
        }
    }

    var body: some View {
        HStack(spacing: zoom.points(6)) {
            MinimumSizePicker(purpose: .rapidChanges, minimumMB: Binding(
                get: { threshold.rawValue },
                set: { if let value = RapidChangeThreshold(rawValue: $0) { threshold = value } }
            ))
            Menu {
                ForEach([RapidDepth.smart, .deepest], id: \.self) { item in
                    depthButton(item)
                }
                Menu(language.text("限制层级")) {
                    ForEach(RapidDepth.allCases.filter { $0.limit != nil }, id: \.self) { item in
                        depthButton(item)
                    }
                }
            } label: {
                Text(depth.label(language))
            }
            .controlSize(zoom.smallControl)
            .fixedSize()
            .accessibilityLabel(language.text("定位深度"))
            .accessibilityValue(depth.label(language))
            .accessibilityIdentifier("rapid-change-depth")
            .help(language.text("智能模式合并分散的小项。最深模式保留达标的最深目录。限制层级从当前目录的下一层开始计算。"))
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

struct RapidDetailView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let path: String
    let detail: DirectoryActivityWindow.Breakdown?
    let failed: Bool
    let close: () -> Void
    @State private var sort = FileListSort<ActivityBrowser.Column>(field: .magnitude, ascending: false)

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(5)) {
            HStack(spacing: zoom.points(6)) {
                Button(action: close) {
                    Label(language.text("返回"), systemImage: "chevron.left")
                }
                .accessibilityIdentifier("rapid-detail-back")
                Text(language.text("剩余变化明细")).font(zoom.caption.weight(.semibold))
                Spacer(minLength: 0)
                if model.currentDirectoryPath != path {
                    Button(language.text("进入目录")) {
                        close()
                        model.openDirectory(path)
                    }
                }
            }
            .controlSize(zoom.smallControl)
            Text(verbatim: path).lineLimit(1).truncationMode(.middle).font(zoom.caption2)
                .foregroundStyle(.secondary).help(path)
            if let detail {
                let rows = sort.field == .name
                    ? detail.files.sorted { sort.namePrecedes($0.key, $1.key, tie: $0.key < $1.key) }
                    : ActivityBrowser.ordered(detail.files, by: sort)
                FileListSectionHeading(title: language.text("净变化") + " " + language.signedBytes(detail.net),
                                       count: language.text("\(rows.count) 项"))
                    .help(language.text("不限制大小和方向，已扣除单独列出的文件和子目录变化。"))
                if detail.unresolved != 0 {
                    Text(language.text("无法定位到文件的净额 \(language.signedBytes(detail.unresolved))"))
                        .font(zoom.formDetail).foregroundStyle(.secondary)
                }
                if rows.isEmpty {
                    Text(language.text("此时段没有可用的文件明细。")).foregroundStyle(.secondary)
                } else {
                    FileListTable(title: {
                        FileListHeading(label: "名称", field: .name, sort: $sort, ascendingFirst: true,
                                        identifier: "rapid-detail-name")
                    }, columns: {
                        FileListHeading(label: "净变化", field: .change, sort: $sort, width: 90,
                                        identifier: "rapid-detail-change")
                    }) {
                        ForEach(rows, id: \.key) { row in
                            let historical = detail.historical.contains(row.key)
                            FileListRow(name: String(row.key.dropFirst(path == "/" ? 1 : path.count + 1)),
                                        detail: historical ? language.text("当前未纳入索引") : nil,
                                        symbol: historical ? "clock" : "doc") {
                                FileListCell(value: language.signedBytes(row.value), width: 90,
                                             tint: MetricView.changeTint(row.value))
                            }
                            .help(row.key)
                            .pathContextMenu(row.key, canReveal: !historical)
                        }
                    }
                }
            } else if failed {
                Text(language.text("暂时无法读取该项明细，请返回列表刷新。")).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
