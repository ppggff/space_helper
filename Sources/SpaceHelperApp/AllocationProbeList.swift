import SwiftUI

struct AllocationProbeList: View {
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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(language.text("复测文件")).font(.headline)
                    Text(location.displayName(in: language)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(language.text("完成")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            if model.isMonitoring && probes.discoveredLocations.contains(location.id) {
                HStack {
                    Text(language.text("候选文件") + " " + allRows.count.formatted())
                    Spacer()
                    if let estimate = allRows.map(\.nextAttempt).max() {
                        Text(language.text("预计轮完") + " " + time(estimate))
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                TextField(language.text("筛选路径"), text: $filter)
                if rows.isEmpty {
                    Text(language.text(allRows.isEmpty ? "未发现需要复测的大型稀疏文件" : "没有匹配的文件"))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 8) {
                        Text(language.text("路径")).frame(maxWidth: .infinity, alignment: .leading)
                        header("逻辑", width: 72)
                        header("已分配", width: 72)
                        header("上次复测", width: 84)
                        header("预计下次", width: 84)
                        header("状态", width: 72)
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    List(Array(rows.dropFirst(visiblePage * pageSize).prefix(pageSize))) { row in
                        rowView(row)
                    }
                    .listStyle(.inset)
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
                    .controlSize(.small)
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
        .padding(14)
        .frame(minWidth: 730, idealWidth: 850, minHeight: 340, idealHeight: 450)
        .onChange(of: filter) { page = 0 }
        .onChange(of: lastPage) { _, limit in page = min(page, limit) }
    }

    private func header(_ label: String.LocalizationValue, width: CGFloat) -> some View {
        Text(language.text(label)).frame(width: width, alignment: .trailing)
    }

    private func rowView(_ row: AllocationProbeRow) -> some View {
        HStack(spacing: 8) {
            Text(row.path)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(row.path)
            Text(language.bytes(Int64(clamping: row.logical))).frame(width: 72, alignment: .trailing)
            Text(language.bytes(Int64(clamping: row.allocated))).frame(width: 72, alignment: .trailing)
            Text(row.lastAttempt.map(time) ?? "—").frame(width: 84, alignment: .trailing)
            Text(time(row.nextAttempt)).frame(width: 84, alignment: .trailing)
            Text(language.text(row.unreadable ? "暂不可读" : (row.lastAttempt == nil ? "待复测" : "已复测")))
                .foregroundStyle(row.unreadable ? .orange : .secondary)
                .frame(width: 72, alignment: .trailing)
        }
        .font(.caption.monospacedDigit())
    }

    private func time(_ date: Date) -> String {
        let showDate = !Calendar.current.isDateInToday(date)
        return date.formatted(Date.FormatStyle(date: showDate ? .abbreviated : .omitted,
                                               time: .shortened, locale: language.locale))
    }
}
