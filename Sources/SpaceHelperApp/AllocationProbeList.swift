import SwiftUI
import SpaceHelperCore

struct AllocationProbeList: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLanguage) private var language
    let location: MonitorLocation
    /// The location whose files are checked. It can cover more than this one.
    let ownerID: UUID
    let model: IndexViewModel
    @ObservedObject var probes: AllocationProbes
    @State private var filter = ""
    @State private var page = 0
    private let pageSize = 80

    enum Column: String {
        case name, logical, allocated, last, next, status

        var size: FileColumn { FileColumn(rawValue, self == .last || self == .next ? 84 : 72) }
    }
    private let columns: [Column] = [.logical, .allocated, .last, .next, .status]
    @State private var sort = FileListSort<Column>(field: .name)

    static func ordered(_ rows: [AllocationProbeRow], by sort: FileListSort<Column>) -> [AllocationProbeRow] {
        rows.sorted { a, b in
            switch sort.field {
            case .name: return sort.namePrecedes(PathRules.name(of: a.path), PathRules.name(of: b.path), tie: a.path < b.path)
            case .logical: return sort.precedes(a.logical, b.logical, tie: a.path < b.path)
            case .allocated: return sort.precedes(a.allocated, b.allocated, tie: a.path < b.path)
            case .last: return sort.precedes(a.lastAttempt, b.lastAttempt, tie: a.path < b.path)
            case .next: return sort.precedes(a.nextAttempt, b.nextAttempt, tie: a.path < b.path)
            case .status: return sort.precedes(a.probeStatus.rawValue, b.probeStatus.rawValue, tie: a.path < b.path)
            }
        }
    }

    var body: some View {
        let allRows = probes.rows(of: location, ownerID: ownerID)
        let filtered = filter.isEmpty ? allRows : allRows.filter { $0.path.localizedStandardContains(filter) }
        let rows = Self.ordered(filtered, by: sort)
        let lastPage = max(0, (rows.count - 1) / pageSize)
        let visiblePage = min(page, lastPage)
        VStack(alignment: .leading, spacing: zoom.points(10)) {
            HStack {
                VStack(alignment: .leading, spacing: zoom.points(3)) {
                    Text(language.text("复测文件")).font(zoom.formTitle)
                    Text(location.displayName(in: language)).font(zoom.formDetail).foregroundStyle(.secondary)
                }
                Spacer()
                Button(language.text("完成")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .sheetHeaderControl(zoom)
            }
            if model.isMonitoring && probes.discoveredLocations.contains(ownerID) {
                HStack {
                    Text(language.text("候选文件") + " " + allRows.count.formatted())
                    Spacer()
                    if let estimate = allRows.map(\.nextAttempt).max() {
                        Text(language.text("预计轮完") + " " + time(estimate))
                    }
                }
                .font(zoom.formDetail).foregroundStyle(.secondary)
                TextField(language.text("筛选路径"), text: $filter)
                if rows.isEmpty {
                    Text(language.text(allRows.isEmpty ? "未发现需要复测的大型稀疏文件" : "没有匹配的文件"))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    FileListTable(id: "allocation-probes", sizes: columns.map(\.size), title: { header("名称", .name) },
                                  columns: { layout in
                        header("逻辑", .logical, layout)
                        header("已分配", .allocated, layout)
                        header("上次复测", .last, layout)
                        header("预计下次", .next, layout)
                        header("状态", .status, layout)
                    }) { layout in
                        ForEach(rows.dropFirst(visiblePage * pageSize).prefix(pageSize)) { row in rowView(row, layout) }
                    }
                }
                if lastPage > 0 {
                    HStack {
                        Spacer()
                        Button { page = visiblePage - 1 } label: { Image(systemName: "chevron.left") }
                            .disabled(visiblePage == 0)
                            .accessibilityLabel(language.text("上一页"))
                        Text("\(visiblePage + 1) / \(lastPage + 1)").monospacedDigit()
                        Button { page = visiblePage + 1 } label: { Image(systemName: "chevron.right") }
                            .disabled(visiblePage == lastPage)
                            .accessibilityLabel(language.text("下一页"))
                    }
                    .font(zoom.formDetail)
                    .controlSize(zoom.smallControl)
                }
            } else if model.isMonitoring {
                ProgressView(language.text("正在发现复测文件"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(language.text("开始监控后显示复测文件"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(zoom.points(FileListLayout.containerInset))
        .frame(minWidth: zoom.points(730), idealWidth: zoom.points(850), minHeight: zoom.points(340), idealHeight: zoom.points(450))
        .onChange(of: sort) { page = 0 }
        .onChange(of: filter) { page = 0 }
        .onChange(of: lastPage) { _, limit in page = min(page, limit) }
    }

    private func header(_ label: String.LocalizationValue, _ column: Column, _ layout: FileColumnLayout? = nil) -> some View {
        FileListHeading(label: label, field: column, sort: $sort,
                        ascendingFirst: column == .name || column == .next || column == .status,
                        identifier: "probe-sort-" + column.rawValue, resize: layout.map { ($0, column.size) })
    }

    private func rowView(_ row: AllocationProbeRow, _ layout: FileColumnLayout) -> some View {
        FileListRow(name: PathRules.name(of: row.path), detail: (row.path as NSString).deletingLastPathComponent) {
            FileListCell(value: language.bytes(Int64(clamping: row.logical)), width: layout.width(Column.logical.size))
            FileListCell(value: language.bytes(Int64(clamping: row.allocated)), width: layout.width(Column.allocated.size))
            FileListCell(value: row.lastAttempt.map(time) ?? "—", width: layout.width(Column.last.size))
            FileListCell(value: time(row.nextAttempt), width: layout.width(Column.next.size))
            FileListCell(value: language.text(row.probeStatus.label),
                         width: layout.width(Column.status.size), tint: row.unreadable ? .orange : .secondary)
        }
        .help(row.path)
        .pathContextMenu(row.path)
    }

    private func time(_ date: Date) -> String {
        let showDate = !Calendar.current.isDateInToday(date)
        return date.formatted(Date.FormatStyle(date: showDate ? .abbreviated : .omitted,
                                               time: .shortened, locale: language.locale))
    }
}

private extension AllocationProbeRow {
    enum Status: Int {
        case queued, checked, unreadable

        var label: String.LocalizationValue {
            switch self {
            case .queued: "待复测"
            case .checked: "已复测"
            case .unreadable: "暂不可读"
            }
        }
    }

    var probeStatus: Status { unreadable ? .unreadable : (lastAttempt == nil ? .queued : .checked) }
}
