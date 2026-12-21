import SwiftUI
import SpaceHelperCore

struct DirectoryAnalysisFilters: Equatable {
    let settings: AnalysisOptions
    let threshold: RapidChangeThreshold
    let direction: RapidChangeDirection

    func options(historical: Bool) -> AnalysisOptions {
        var options = settings
        options.reuse = true
        options.meetsMinimumOnly = !historical || threshold.bytes > 0
        switch direction {
        case .all: options.direction = .all
        case .growth: options.direction = .growth
        case .shrinkage: options.direction = .shrinkage
        }
        return options
    }
}

struct HistoricalAnalysisPresentation {
    let filters: DirectoryAnalysisFilters
    let value: DirectoryAnalysis
}

struct DirectoryAnalysisView: View {
    let model: IndexViewModel
    let threshold: RapidChangeThreshold
    let direction: RapidChangeDirection
    @Binding var sort: RapidChangeSort
    let total: Int64?
    let scroll: RapidScrollState
    @Binding var pending: RapidFileVisit?
    let showFiles: (String) -> Void
    var historicalID: UUID?
    var historicalAnalysis: HistoricalAnalysisPresentation?
    var historicalPath: String?
    var openHistorical: ((String) -> Void)?
    @Binding var settings: AnalysisOptions
    @State private var page: LoadedPage?
    @State private var livePage: LoadedPage?
    @State private var failed = false
    @State private var exposed = false
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom

    private struct Source: Equatable {
        let path: String
        let interval: TimeInterval?
        let snapshotID: UUID?
        let historical: Bool
    }

    private struct LoadedPage {
        let query: Query
        let value: DirectoryAnalysis
    }

    private struct Query: Equatable {
        let source: Source
        let filters: DirectoryAnalysisFilters
        let identity: [String]
    }

    private func updateExposure() {
        exposed = !NSApp.isHidden && NSApp.windows.contains {
            $0.identifier?.rawValue == "main" && $0.isVisible && !$0.isMiniaturized &&
                $0.occlusionState.contains(.visible)
        }
    }

    var body: some View {
        let source = Source(path: historicalPath ?? model.currentDirectoryPath, interval: model.changeInterval.seconds,
                            snapshotID: historicalID, historical: historicalPath != nil)
        let filters = DirectoryAnalysisFilters(settings: settings, threshold: threshold, direction: direction)
        let query = Query(source: source, filters: filters, identity: model.trendIdentity)
        let initial = historicalAnalysis.map {
            LoadedPage(query: Query(source: source, filters: $0.filters, identity: query.identity), value: $0.value)
        }
        let matching = [source.historical ? page : livePage, initial].compactMap { $0 }.first {
            $0.query.source == source && $0.query.identity == query.identity
        }
        let retained = page.flatMap {
            $0.query.identity == query.identity && $0.query.source.historical == source.historical ? $0 : nil
        }
        let displayed = matching ?? retained
        return Group {
            if source.historical && source.snapshotID == nil {
                Text(language.text("所选时段没有可用于统计的完整记录。")).font(zoom.caption).foregroundStyle(.secondary)
            } else if let displayed {
                let page = displayed.value
                let applied = displayed.query.filters
                AnalysisTable(page: page, direction: applied.direction, sort: $sort, total: total,
                              directory: displayed.query.source.path, scroll: scroll, pending: $pending,
                              showFiles: showFiles, toggle: { id in
                    if !settings.toggled.insert(id).inserted { settings.toggled.remove(id) }
                    settings.pinnedDepth = settings.toggled.isEmpty ? nil : page.initialDepth
                }, open: { path in
                    if let openHistorical { openHistorical(path) } else { model.openDirectory(path) }
                }, more: {
                    settings.limit = min(50_000, settings.limit + 600)
                }, atLimit: applied.settings.limit >= 50_000, expansion: applied.settings.expansion, changeExpansion: { choice in
                    settings.expansion = choice
                    settings.toggled.removeAll()
                    settings.pinnedDepth = nil
                    settings.limit = 600
                }, historical: displayed.query.source.historical)
                    .allowsHitTesting(displayed.query.source == source && applied == filters)
            } else if failed {
                Text(language.text(source.historical ? "暂时无法读取所选时段" : "暂时无法读取快速变化"))
                    .font(zoom.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { updateExposure() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            if (note.object as? NSWindow)?.identifier?.rawValue == "main" { updateExposure() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in exposed = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in updateExposure() }
        .onChange(of: model.windowVisible) { updateExposure() }
        .task(id: model.windowVisible && exposed ? query : nil) {
            guard model.windowVisible, exposed, !source.historical || source.snapshotID != nil else { return }
            if source.historical, initial?.query == query {
                page = initial
                failed = false
                return
            }
            var options = filters.options(historical: source.historical)
            while !Task.isCancelled {
                do {
                    let value = try await model.analysisPage(directory: source.path, interval: source.interval,
                                                             threshold: threshold, options: options, snapshotID: source.snapshotID)
                    guard !Task.isCancelled else { return }
                    if page?.query != query || page?.value != value {
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            let loaded = LoadedPage(query: query, value: value)
                            page = loaded
                            if !source.historical { livePage = loaded }
                        }
                    }
                    failed = false
                    options.reuse = false
                } catch {
                    guard !Task.isCancelled else { return }
                    failed = true
                }
                if source.historical { return }
                // A day of directory history may contain hundreds of thousands
                // of postings. Do not rebuild it on the rapid list's cadence.
                let delay = source.interval.map { $0 <= 60 ? 4 : ($0 <= 3600 ? 12 : 30) } ?? 20
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }
}

struct AnalysisTable: View {
    let page: DirectoryAnalysis
    let direction: RapidChangeDirection
    @Binding var sort: RapidChangeSort
    let total: Int64?
    let directory: String
    let scroll: RapidScrollState
    @Binding var pending: RapidFileVisit?
    let showFiles: (String) -> Void
    let toggle: (String) -> Void
    let open: (String) -> Void
    let more: () -> Void
    let atLimit: Bool
    let expansion: AnalysisOptions.Expansion
    let changeExpansion: (AnalysisOptions.Expansion) -> Void
    var historical = false
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    @State private var projection: Projection?
    private let allocatedColumn = FileColumn("allocated", 72)
    private let changeColumn = FileColumn("change", 78)

    private struct Order: Equatable, Sendable {
        let rows: [DirectoryAnalysis.Row]
        let sort: RapidChangeSort
        let language: InterfaceLanguage
    }

    private struct Projection: Sendable {
        let order: Order
        let rows: [DirectoryAnalysis.Row]
        let ids: [String]
    }

    private func amount(_ bytes: Int64) -> String {
        bytes == 0 ? language.bytes(0) : language.signedBytes(bytes)
    }

    private func metric(_ name: String.LocalizationValue, _ value: Int64) -> some View {
        let available = !historical || page.timeline?.from != nil
        return VStack(alignment: .leading, spacing: zoom.points(2)) {
            Text(language.text(name)).font(zoom.caption2).foregroundStyle(.secondary)
            Text(available ? amount(value) : "—").font(zoom.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(available ? MetricView.changeTint(value) : .secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private nonisolated static func name(_ row: DirectoryAnalysis.Row, language: InterfaceLanguage) -> String {
        switch row.kind {
        case .folder, .file:
            if row.level >= 6, let parent = PathRules.parentOfNormalizedPath(row.path) {
                "…/" + PathRules.name(of: parent) + "/" + PathRules.name(of: row.path)
            } else { PathRules.name(of: row.path) }
        case .files: language.text(row.delta > 0 ? "直属文件增长" : "直属文件缩小")
        case .otherGrowth: language.text("其他增长")
        case .otherShrinkage: language.text("其他缩小")
        case .unknown: language.text("无法定位")
        }
    }

    private func label(_ choice: AnalysisOptions.Expansion) -> String {
        switch choice {
        case .automatic: language.text("自动")
        case .top: language.text("仅顶层")
        case .expanded: language.text("展开更多层")
        }
    }

    private func symbol(_ row: DirectoryAnalysis.Row) -> String {
        switch row.kind {
        case .folder: "folder.fill"
        case .file: "doc"
        case .files: "doc.on.doc"
        case .unknown: "questionmark.circle"
        default: "ellipsis.circle"
        }
    }

    private nonisolated static func orderedRows(_ order: Order) -> [DirectoryAnalysis.Row] {
        let sort = order.sort
        let field = sort.field
        guard field == .name || field == .allocated || field == .change else { return order.rows }
        var children: [String: [DirectoryAnalysis.Row]] = [:]
        var names = [String: String]()
        var parents = [String]()
        for row in order.rows {
            if Task.isCancelled { return [] }
            if parents.count > row.level { parents.removeLast(parents.count - row.level) }
            children[parents.last ?? "", default: []].append(row)
            parents.append(row.id)
            if field == .name { names[row.id] = name(row, language: order.language) }
        }
        func append(_ parent: String, to result: inout [DirectoryAnalysis.Row]) {
            guard !Task.isCancelled, let children = children[parent] else { return }
            let siblings = children.sorted {
                let order: ComparisonResult
                switch field {
                case .name: order = (names[$0.id] ?? "").localizedStandardCompare(names[$1.id] ?? "")
                case .allocated: order = ($0.allocated ?? 0).compareBytes($1.allocated ?? 0)
                default: order = $0.delta.magnitude.compareBytes($1.delta.magnitude)
                }
                if order == .orderedSame { return $0.id < $1.id }
                return sort.ascending ? order == .orderedAscending : order == .orderedDescending
            }
            for row in siblings { result.append(row); append(row.id, to: &result) }
        }
        var result = [DirectoryAnalysis.Row]()
        result.reserveCapacity(order.rows.count)
        append("", to: &result)
        return result
    }

    private func heading(_ field: DirectorySort, _ title: String) -> some View {
        let arrow = sort.field == field ? (sort.ascending ? " ↑" : " ↓") : ""
        return Button(title + arrow) { sort.select(field) }.buttonStyle(.plain)
    }

    private func line(_ row: DirectoryAnalysis.Row, layout: FileColumnLayout) -> some View {
        let folder = row.kind == .folder
        let review = !historical && direction == .all && row.allocated.map { row.delta > $0 } == true
        let canOpen = folder && (historical || row.allocated != nil)
        let files = row.kind == .files
        return VStack(spacing: zoom.points(2)) {
            HStack(spacing: zoom.points(4)) {
                HStack(spacing: zoom.points(4)) {
                    Button {
                        if !historical && (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.option) && (canOpen || files) {
                            showFiles(row.path)
                        } else if row.expanded != nil { toggle(row.id) }
                        else if canOpen { open(row.path) }
                        else if files { showFiles(row.path) }
                    } label: {
                        HStack(spacing: zoom.points(4)) {
                            Image(systemName: row.expanded == true ? "chevron.down" : "chevron.right")
                                .font(zoom.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                .frame(width: zoom.points(11)).opacity(row.expanded == nil ? 0 : 1)
                            Image(systemName: symbol(row)).frame(width: zoom.points(14))
                                .foregroundStyle(folder ? Color.yellow : Color.secondary)
                            Text(verbatim: Self.name(row, language: language)).truncationMode(.middle)
                                .foregroundStyle(folder ? Color.primary : Color.secondary)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(row.expanded == nil && !canOpen && !files)
                    .accessibilityValue(row.expanded.map { language.text($0 ? "已展开" : "已折叠") } ?? "")
                    .padding(.leading, zoom.points(CGFloat(min(row.level, 6)) * 10))
                    if review {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityLabel(language.text("待核对"))
                            .help(language.text("增长超过当前占用。请核对所选时段的记录是否完整，或等待索引更新。"))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(row.allocated.map { historical ? language.text("约 \(language.bytes($0))") : language.bytes($0) } ?? (folder ? "—" : ""))
                    .foregroundStyle(.secondary).frame(width: zoom.points(layout.width(allocatedColumn)), alignment: .trailing)
                Text(historical && row.kind == .unknown && row.delta == 0 ? "—" : amount(row.delta))
                    .foregroundStyle(MetricView.changeTint(row.delta))
                    .frame(width: zoom.points(layout.width(changeColumn)), alignment: .trailing)
                Button { open(row.path) } label: {
                    Image(systemName: "arrow.right.circle").frame(width: zoom.points(16))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).opacity(canOpen ? 1 : 0)
                .disabled(!canOpen).accessibilityHidden(!canOpen)
                .help(language.text("进入目录"))
            }
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(.quaternary.opacity(0.2))
                    if let allocated = row.allocated, let total {
                        RoundedRectangle(cornerRadius: 2).fill(.blue.opacity(0.65))
                            .frame(width: geometry.size.width * min(1, Double(allocated) / Double(total)))
                        if row.delta != 0 && !review {
                            RoundedRectangle(cornerRadius: 2).fill(MetricView.changeTint(row.delta))
                                .frame(width: geometry.size.width * min(0.2, Double(row.delta.magnitude) / Double(max(1, allocated))))
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
            }
            .frame(height: zoom.points(3))
        }
        .padding(.vertical, zoom.points(4))
        .contextMenu {
            if !historical && (canOpen || files) {
                Button(language.text("查看文件列表")) { showFiles(row.path) }
            }
        }
        .help(row.path + (row.kind == .unknown ? "\n" + language.text("历史明细不足，仅能确定这部分净变化。") : ""))
    }

    var body: some View {
        let order = Order(rows: page.rows, sort: sort, language: language)
        let current = projection?.order == order ? projection : nil
        let visibleRows = current?.rows ?? page.rows
        let ids = current?.ids ?? page.rows.map(\.id)
        return VStack(spacing: zoom.points(4)) {
            HStack(spacing: zoom.points(8)) {
                metric("增长", page.growth)
                metric("缩小", page.shrinkage)
                if page.unknown != 0 { metric("无法定位", page.unknown) }
                metric("净变化", page.net)
            }
            .padding(.horizontal, zoom.points(6))
            .padding(.vertical, zoom.points(3))
            .help(historical ? "" : language.text("顶部汇总包含低于门槛的变化。列表保留达标项目及用于展开它们的上级目录。"))
            FileColumnSizing("tree-changes", columns: [allocatedColumn, changeColumn],
                             reserved: 28) { layout in
                ScrollViewReader { proxy in
                    VStack(spacing: 0) {
                        HStack(spacing: zoom.points(4)) {
                            Menu {
                                ForEach(AnalysisOptions.Expansion.allCases, id: \.self) { choice in
                                    Button { changeExpansion(choice) } label: {
                                        if expansion == choice { Label(label(choice), systemImage: "checkmark") }
                                        else { Text(label(choice)) }
                                    }
                                }
                            } label: {
                                Label(label(expansion), systemImage: "list.bullet.indent")
                            }
                            .menuStyle(.borderlessButton)
                            .controlSize(.small)
                            .fixedSize()
                            .accessibilityLabel(language.text("展开层级"))
                            .help(language.text("自动模式优先保留同级目录。选择展开层级可重置手动展开状态。"))
                            if page.rows.count > 20 {
                                Button {
                                    if let first = visibleRows.first { proxy.scrollTo(first.id, anchor: .top) }
                                } label: {
                                    Image(systemName: "arrow.up.to.line")
                                }
                                .buttonStyle(.plain)
                                .help(language.text("返回顶部"))
                                .accessibilityLabel(language.text("返回顶部"))
                            }
                            heading(.name, language.text("名称")).frame(maxWidth: .infinity, alignment: .leading)
                            layout.heading(allocatedColumn, zoom: zoom) { heading(.allocated, language.text(historical ? "目录占用" : "当前占用")) }
                            layout.heading(changeColumn, zoom: zoom) {
                                heading(.change, language.text(direction == .all ? "净变化" : direction.label))
                            }
                            Color.clear.frame(width: zoom.points(16), height: 1)
                        }
                        .frame(height: zoom.points(24))
                        .background(.quaternary.opacity(0.12))
                        .foregroundStyle(.secondary)
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(visibleRows) { row in line(row, layout: layout) }
                                if page.truncated {
                                    if atLimit { Text(language.text("请进入子目录继续查看")).foregroundStyle(.secondary) }
                                    else { Button(language.text("显示更多"), action: more).buttonStyle(.borderless) }
                                }
                            }
                            .modifier(RapidScrollTracking(enabled: true, state: scroll,
                                                          rows: ids, proxy: proxy,
                                                          directory: directory, pending: $pending))
                        }
                        .overlay {
                            if page.rows.isEmpty {
                                Text(language.text(!historical ? "没有达到门槛的变化" : page.timeline?.from == nil ?
                                    "所选时段没有可用于统计的完整记录。" : "所选时段暂无可显示的变化"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .id(expansion)
                    }
                }
            }
        }
        .font(zoom.caption2.monospacedDigit())
        .lineLimit(1).minimumScaleFactor(0.8)
        .task(id: order) {
            let work = Task.detached(priority: .userInitiated) {
                let rows = Self.orderedRows(order)
                return Projection(order: order, rows: rows, ids: rows.map(\.id))
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { projection = result }
        }
    }
}

private extension BinaryInteger {
    func compareBytes(_ other: Self) -> ComparisonResult {
        if self == other { return .orderedSame }
        return self < other ? .orderedAscending : .orderedDescending
    }
}
