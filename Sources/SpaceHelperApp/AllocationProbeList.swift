import SwiftUI
import SpaceHelperCore

struct AllocationProbeList: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLanguage) private var language
    let location: MonitorLocation
    @ObservedObject var model: IndexViewModel
    @ObservedObject var probes: AllocationProbes
    @State private var filter = ""
    @State private var page = 0
    private let pageSize = 80

    var body: some View {
        let allRows = probes.rows[location.id] ?? []
        let rows = filter.isEmpty ? allRows : allRows.filter { $0.path.localizedStandardContains(filter) }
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
                    .keyboardShortcut(.defaultAction)
                    .sheetHeaderControl(zoom)
            }
            if model.isMonitoring && probes.discoveredLocations.contains(location.id) {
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
                    FileListTable(title: language.text("名称"), columns: {
                        header("逻辑", width: 72)
                        header("已分配", width: 72)
                        header("上次复测", width: 84)
                        header("预计下次", width: 84)
                        header("状态", width: 72)
                    }) {
                        ForEach(rows.dropFirst(visiblePage * pageSize).prefix(pageSize)) { row in rowView(row) }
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
        .onChange(of: filter) { page = 0 }
        .onChange(of: lastPage) { _, limit in page = min(page, limit) }
    }

    private func header(_ label: String.LocalizationValue, width: CGFloat) -> some View {
        FileListCell(value: language.text(label), width: width, tint: .secondary)
    }

    private func rowView(_ row: AllocationProbeRow) -> some View {
        FileListRow(name: PathRules.name(of: row.path), detail: (row.path as NSString).deletingLastPathComponent) {
            FileListCell(value: language.bytes(Int64(clamping: row.logical)), width: 72)
            FileListCell(value: language.bytes(Int64(clamping: row.allocated)), width: 72)
            FileListCell(value: row.lastAttempt.map(time) ?? "—", width: 84)
            FileListCell(value: time(row.nextAttempt), width: 84)
            FileListCell(value: language.text(row.unreadable ? "暂不可读" : (row.lastAttempt == nil ? "待复测" : "已复测")),
                         width: 72, tint: row.unreadable ? .orange : .secondary)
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
