import SwiftUI
import SpaceHelperCore

enum ActivityPathStatus: Codable, Sendable {
    case indexed(FileMetadata)
    case missing(hasChildren: Bool)
    case unindexed(hasChildren: Bool)
}

struct ActivityPathRow: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let path: String
    let delta: Int64
    let status: ActivityPathStatus?
    let model: IndexViewModel
    let openDirectory: (String) -> Void
    let locate: (FileMetadata) -> Void
    var selected = false
    var usesFileList = false
    var changeWidth: CGFloat = 90
    var isHistoricalDirectory: Bool?

    var body: some View {
        if let isHistoricalDirectory {
            if isHistoricalDirectory {
                Button { if startsBrowseClick() { openDirectory(path) } } label: { row(icon: "chevron.right") }
                    .buttonStyle(BrowseButtonStyle())
            } else {
                row()
            }
        } else {
            activityRow.pathContextMenu(path, detail: spaceDetail, canReveal: canReveal)
        }
    }

    private var spaceDetail: PathSpaceDetail? {
        guard case .indexed(let record) = status else { return nil }
        return PathSpaceDetail(record: record, model: model)
    }

    private var canReveal: Bool {
        if case .missing = status { return false }
        return true
    }

    @ViewBuilder private var activityRow: some View {
        switch status {
        case .indexed(let record):
            Button {
                guard startsBrowseClick() else { return }
                if record.kind == .directory { openDirectory(path) }
                else { locate(record) }
            } label: {
                row(icon: record.kind == .directory ? "chevron.right" : "scope")
            }
            .buttonStyle(BrowseButtonStyle(selected: selected))
        case .missing(let hasChildren):
            historicalRow(language.text("已删除或移走"), hasChildren: hasChildren)
        case .unindexed(let hasChildren):
            historicalRow(language.text("当前未纳入索引"), hasChildren: hasChildren)
        case nil:
            row()
        }
    }

    @ViewBuilder private func historicalRow(_ label: String, hasChildren: Bool) -> some View {
        if hasChildren {
            Button { if startsBrowseClick() { openDirectory(path) } } label: { row(status: label, icon: "chevron.right") }
                .buttonStyle(BrowseButtonStyle())
        } else {
            row(status: label)
        }
    }

    @ViewBuilder private func row(status: String? = nil, icon: String? = nil) -> some View {
        if usesFileList {
            FileListRow(name: PathRules.name(of: path), detail: status, symbol: fileSymbol) {
                FileListCell(value: language.signedBytes(delta), width: changeWidth, tint: MetricView.changeTint(delta))
            }
            .help(path)
        } else {
            HStack(spacing: zoom.points(6)) {
                Text(PathRules.name(of: path)).lineLimit(1).truncationMode(.middle)
                if let status { Text(status).foregroundStyle(.secondary) }
                Spacer()
                Text(language.signedBytes(delta)).monospacedDigit().foregroundStyle(delta > 0 ? .orange : .green)
                if let icon { Image(systemName: icon).accessibilityHidden(true) }
            }
            .font(zoom.caption2)
            .padding(.horizontal, zoom.points(3)).padding(.vertical, zoom.points(2))
            .contentShape(Rectangle())
            .help(path)
        }
    }

    private var fileSymbol: String {
        switch status {
        case .indexed(let record): record.kind == .directory ? "folder" : "doc"
        case .missing(let hasChildren), .unindexed(let hasChildren): hasChildren ? "folder" : "doc"
        case nil: "doc"
        }
    }
}

struct ActivityBrowser: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Bindable var model: IndexViewModel
    @State var directory: String
    var scope: ((String) -> DiskScope)?
    @State private var trail = DirectoryTrail()
    @Environment(\.dismiss) private var dismiss
    @State private var statuses: [String: ActivityPathStatus] = [:]

    @State private var remoteReport: ActivityReport?
    enum Column { case magnitude, name, change }
    @State private var sort = FileListSort<Column>(field: .magnitude, ascending: false)

    static func ordered(_ changes: [String: Int64], by sort: FileListSort<Column>) -> [(key: String, value: Int64)] {
        changes.sorted { a, b in
            switch sort.field {
            case .magnitude: return sort.precedes(a.value.magnitude, b.value.magnitude, tie: a.key < b.key)
            case .name: return sort.namePrecedes(PathRules.name(of: a.key), PathRules.name(of: b.key), tie: a.key < b.key)
            case .change: return sort.precedes(a.value, b.value, tie: a.key < b.key)
            }
        }
    }

    @State private var showingDetails = false
    private struct RemoteSelection: Equatable {
        let directory: String
        let interval: ChangeInterval
        let byPath: Bool
        let date: Date?
        let disks: [String]
    }

    private struct HistorySelection: Equatable {
        let directory: String
        let interval: ChangeInterval
        let changes: [String: Int64]
        let disks: [String]
    }

    var body: some View {
        let counting = scope?(directory)
        let queries = counting?.queries ?? model.queries
        let remote = model.isConnected || counting?.isMerged == true || counting?.holder != nil
        let report = remote ? remoteReport : model.historyReport(at: directory, now: model.lastReportDate ?? Date())
        let changes = report?.children ?? [:]
        let rows = Self.ordered(changes, by: sort)
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            HStack {
                Text(language.text("全部变化")).font(zoom.formTitle).fixedSize()
                Spacer(minLength: zoom.points(6))
                IntervalPicker(interval: $model.changeInterval, byPath: $model.changesByPath)
                    .sheetHeaderControl(zoom)
                Button(language.text("完成")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .sheetHeaderControl(zoom)
            }
            DirectoryBreadcrumb(root: model.rootPath, rootName: PathRules.name(of: model.rootPath),
                                path: directory, trail: trail, model: model, open: browseDirectory)
                .dashboardCard()
            if let report { summary(report) }
            FileListSectionHeading(title: language.text("增长与缩小"), count: language.text("\(rows.count) 项"))
            if rows.isEmpty {
                Text(language.text((counting?.holder ?? model).isRestoringHistory ? "正在载入历史" : "没有已记录的子项变化")).font(zoom.formDetail).foregroundStyle(.secondary)
            } else {
                let change = FileColumn("change", 90)
                FileListTable(id: "all-changes", sizes: [change], title: {
                    FileListHeading(label: "名称", field: .name, sort: $sort, ascendingFirst: true,
                                    identifier: "activity-sort-name")
                }, columns: { layout in
                    FileListHeading(label: "净变化", field: .change, sort: $sort,
                                    identifier: "activity-sort-change", resize: (layout, change))
                }) { layout in
                    ForEach(rows, id: \.key) { row in
                        ActivityPathRow(path: row.key, delta: row.value, status: statuses[row.key], model: model,
                                        openDirectory: browseDirectory, locate: { record in
                                            model.locate(record, afterOpening: { dismiss() })
                                        }, usesFileList: true, changeWidth: layout.width(change))
                    }
                }
            }
        }
        .padding(zoom.points(FileListLayout.containerInset))
        .frame(minWidth: zoom.points(520), idealWidth: zoom.points(640), minHeight: zoom.points(410), idealHeight: zoom.points(540), alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .task(id: RemoteSelection(directory: directory, interval: model.changeInterval, byPath: model.changesByPath, date: model.lastReportDate, disks: counting?.identity ?? [])) {
            guard remote else { return }
            let report = await queries.activityReport(directory: directory, interval: model.changeInterval.seconds)
            if !Task.isCancelled { remoteReport = report }
        }
        .task(id: HistorySelection(directory: directory, interval: model.changeInterval, changes: changes, disks: counting?.identity ?? [])) {
            let resolved = await queries.activityPaths(rows.map(\.key), includeHistory: true, interval: model.changeInterval.seconds)
            if !Task.isCancelled { statuses = resolved }
        }
    }

    private func summary(_ report: ActivityReport) -> some View {
        let notes = details(report)
        return HStack(spacing: zoom.points(10)) {
            Text(language.text("目录净变化")).foregroundStyle(.secondary)
            Text(language.signedBytes(report.net)).foregroundStyle(MetricView.changeTint(report.net))
                .font(zoom.formBody.bold()).monospacedDigit()
            Divider().frame(height: zoom.points(14))
            Text(language.text("净速率")).foregroundStyle(.secondary)
            Text(language.rate(report.directoryRate)).font(zoom.formBody.bold()).monospacedDigit()
                .help(language.text("最近 60 秒"))
            Spacer(minLength: 0)
            Button { showingDetails.toggle() } label: {
                Label(language.text("统计详情"), systemImage: report.complete ? "info.circle" : "exclamationmark.circle")
                    .foregroundStyle(report.complete ? Color.accentColor : .orange)
            }
            .buttonStyle(.plain)
            .help(notes.joined(separator: "\n"))
            .accessibilityIdentifier("activity-details")
            .popover(isPresented: $showingDetails) {
                VStack(alignment: .leading, spacing: zoom.points(6)) {
                    Text(language.text("统计详情")).font(zoom.formTitle)
                    ForEach(notes, id: \.self) { note in
                        Text(note).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(zoom.formDetail).frame(width: zoom.points(290), alignment: .leading)
                .padding(zoom.points(12))
            }
        }
        .font(zoom.formDetail).lineLimit(1).padding(zoom.points(8)).nativeGroupBackground()
    }

    private func details(_ report: ActivityReport) -> [String] {
        let from = report.from.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: language.locale))
        let resolution = report.resolution == 3600 ? language.text(" · 按小时汇总") :
            report.resolution == 60 ? language.text(" · 按分钟汇总") : ""
        var notes = [language.text("统计起点 \(from)") + resolution, language.text("净速率") + " · " + language.text("最近 60 秒")]
        if report.replayed == true { notes.append(language.text("净变化已计入日志补录。补录时刻不代表文件实际变化的时间。")) }
        if !report.complete {
            notes.append([report.gap ? language.text("含监控中断") : nil,
                          report.incompleteCoverage ? language.text("含未覆盖路径") : nil,
                          report.limited ? language.text("部分路径只保留上级汇总") : nil,
                          language.text("仅显示已记录时段")].compactMap { $0 }.joined(separator: " · "))
        }
        let labels = ["coverage": language.text("权限补读"), "replay": language.text("启动补放"),
                      "calibration": language.text("校准"), "recovery": language.text("恢复重扫"),
                      "allocationProbe": language.text("复测发现"), "restricted": language.text("受限目录")]
        notes += Self.sharingNotes(net: report.net, sources: report.sources, byPath: report.byPath == true, language: language)
        for key in report.sources.keys.sorted()
        where key != ActivityReport.sharedAllocationKey && key != ActivityReport.duplicateAllocationKey {
            guard let value = report.sources[key], value != 0 else { continue }
            notes.append((labels[key] ?? language.text("其他")) + " " + language.signedBytes(value))
        }
        return notes
    }

    /// Gives the other measure, and what neither can tell.
    static func sharingNotes(net: Int64, sources: [String: Int64], byPath: Bool, language: InterfaceLanguage) -> [String] {
        let duplicate = sources[ActivityReport.duplicateAllocationKey] ?? 0
        let uncertain = (sources[ActivityReport.sharedAllocationKey] ?? 0) - duplicate
        var notes: [String] = []
        if duplicate != 0 {
            notes.append(byPath ? language.text("实际占用变化 \(language.signedBytes(net - duplicate))")
                         : language.text("按路径统计为 \(language.signedBytes(net + duplicate))"))
        }
        if uncertain != 0 {
            notes.append(language.text("可能还与其他文件共享的部分 \(language.signedBytes(uncertain))，按全部大小计入"))
        }
        return notes
    }

    private func browseDirectory(_ path: String) {
        guard path != directory else { return }
        let proceed = {
            remoteReport = nil
            trail.visit(directory)
            trail.visit(path)
            directory = path
        }
        model.checkDirectoryOpen(path, proceed: proceed)
    }
}
