import SwiftUI
import SpaceHelperCore

struct SpaceMapDetailsView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let title: String
    let rows: [SearchResult]
    @State private var selected: SearchResult?
    let model: IndexViewModel
    var isSheet = false
    var hasFilteredItems = false
    let close: () -> Void

    enum Column { case name, allocated }
    @State private var sort = FileListSort<Column>(field: .allocated, ascending: false)

    // The map already supplies rows in descending order of allocated size.
    static func ordered(_ rows: [SearchResult], by sort: FileListSort<Column>) -> [SearchResult] {
        switch sort.field {
        case .allocated: return sort.ascending ? Array(rows.reversed()) : rows
        case .name:
            return rows.sorted { sort.namePrecedes($0.metadata.name, $1.metadata.name, tie: $0.id < $1.id) }
        }
    }

    var body: some View {
        let current = selected.flatMap { item in model.results.first { $0.id == item.id } }
        return VStack(alignment: .leading, spacing: zoom.points(10)) {
            HStack {
                if selected != nil && !rows.isEmpty {
                    let back = Button(language.text("返回项目")) { selected = nil }
                    if isSheet { back.sheetHeaderControl(zoom) } else { back }
                }
                Text(selected?.metadata.name ?? title).font(zoom.formTitle).textSelection(.enabled)
                    .pathContextMenu(for: current?.metadata, model: model)
                Spacer(minLength: zoom.points(10))
                if isSheet {
                    Button(language.text("完成"), action: close)
                        .keyboardShortcut(.cancelAction)
                        .sheetHeaderControl(zoom)
                } else {
                    Button(language.text("返回图表"), action: close).buttonStyle(PanelLinkStyle())
                }
            }
            if let selected = current {
                ScrollView {
                    VStack(alignment: .leading, spacing: zoom.points(5)) {
                        let path = model.relativePath(selected.id)
                        if path != selected.metadata.name {
                            Text(path).font(zoom.formDetail).foregroundStyle(.secondary).textSelection(.enabled)
                                .pathContextMenu(for: selected.metadata, model: model)
                        }
                        LabeledContent(language.text("按路径分配量"), value: language.bytes(selected.displayAllocatedSize))
                        let total = max(1, model.currentDirectoryTotals?.allocatedSize ?? 0)
                        LabeledContent(language.text("占当前目录"), value: UIFormat.percent(Double(selected.displayAllocatedSize) / Double(total)))
                        let delta = model.directoryChanges[selected.id] ?? 0
                        LabeledContent(language.text("\(language.text(model.changeInterval.label))净变化"), value: language.signedBytes(delta))
                            .foregroundStyle(MetricView.changeTint(delta))
                        HStack {
                            Spacer()
                            if selected.metadata.kind == .directory {
                                Button(language.text("进入目录")) { model.open(selected) }
                            } else {
                                Button(language.text("在列表中定位")) { model.locate(selected.metadata, afterOpening: close) }
                            }
                        }
                    }
                }
            } else if selected != nil || rows.isEmpty {
                Text(language.text(selected == nil && hasFilteredItems ? "没有符合显示门槛的项目" : "当前目录中已没有这些项目"))
                    .foregroundStyle(.secondary)
            } else {
                Text(language.text("\(rows.count) 项")).font(zoom.formDetail).foregroundStyle(.secondary)
                let allocated = FileColumn("allocated", 72)
                let ordered = Self.ordered(rows, by: sort)
                FileListTable(id: "space-map", sizes: [allocated], title: {
                    FileListHeading(label: "名称", field: .name, sort: $sort, ascendingFirst: true,
                                    identifier: "space-map-sort-name")
                }, columns: { layout in
                    FileListHeading(label: "已分配", field: .allocated, sort: $sort,
                                    identifier: "space-map-sort-allocated", resize: (layout, allocated))
                }) { layout in
                    ForEach(ordered) { item in
                        Button {
                            guard startsBrowseClick() else { return }
                            if item.metadata.kind != .directory { selected = item }
                            model.select(item.metadata)
                        } label: {
                            FileListRow(name: item.metadata.name, symbol: item.metadata.kind == .directory ? "folder" : "doc") {
                                FileListCell(value: language.bytes(item.displayAllocatedSize), width: layout.width(allocated))
                            }
                        }
                        .buttonStyle(BrowseButtonStyle(selected: model.locatedPath == item.id))
                        .help(item.id)
                        .pathContextMenu(for: item.metadata, model: model)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
