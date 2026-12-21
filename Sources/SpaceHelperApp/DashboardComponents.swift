import Combine
import SwiftUI
import SpaceHelperCore

struct MetricView: View {
    @Environment(\.interfaceScale) private var zoom
    let title: String
    let value: String
    let detail: Text
    let tint: Color
    let badge: String?
    private var detailFont: Font?

    init(title: String, value: String, detail: String, tint: Color = .primary, detailFont: Font? = nil) {
        self.init(title: title, value: value, detail: Text(verbatim: detail), tint: tint)
        self.detailFont = detailFont
    }

    init(title: String, value: String, detail: Text, tint: Color = .primary, badge: String? = nil) {
        self.title = title
        self.value = value
        self.detail = detail
        self.tint = tint
        self.badge = badge
    }

    static func changeTint(_ bytes: Int64) -> Color {
        if bytes == 0 { return .secondary }
        return bytes > 0 ? .orange : .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(2)) {
            if let badge {
                HStack(spacing: zoom.points(4)) {
                    Text(title)
                    Spacer(minLength: 0)
                    Text(badge).monospacedDigit().fixedSize()
                }
                .font(detailFont ?? zoom.caption2).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Text(title).font(detailFont ?? zoom.caption2).foregroundStyle(.secondary)
            }
            Text(value).font(zoom.headline).foregroundStyle(tint).lineLimit(1)
            detail.font(detailFont ?? zoom.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(zoom.points(7))
        .nativeGroupBackground()
    }
}

extension View {
    func dashboardCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return background(.background, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.quaternary).allowsHitTesting(false) }
    }

    func nativeGroupBackground() -> some View {
        // Keep the content insets and drop zones while taking the surface from the system.
        background {
            GroupBox { Color.clear }
                .groupBoxStyle(.automatic)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

}

struct PanelLinkStyle: ButtonStyle {
    @Environment(\.interfaceScale) private var zoom
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(zoom.caption.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

struct IntervalPicker: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Binding var interval: ChangeInterval

    var body: some View {
        Picker(language.text("时间范围"), selection: $interval) {
            ForEach(ChangeInterval.allCases, id: \.self) { interval in
                Text(language.text(interval.label)).tag(interval)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(zoom.smallControl)
        .fixedSize()
        .accessibilityIdentifier("change-interval")
    }
}

enum DashboardPanelMetrics {
    static let inset: CGFloat = 8
    static let headerHeight: CGFloat = 29
}

enum DashboardStorageScope: String, Codable {
    case directory, disk
}

struct PanelView<Trailing: View, Content: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.dashboardDragHandle) private var dashboardDragHandle
    let title: String
    var storageScope: Binding<DashboardStorageScope>? = nil
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: zoom.points(6)) {
                panelTitle
                if let storageScope {
                    storageScopeButton(storageScope)
                    Spacer(minLength: 0)
                }
                trailing.lineLimit(1)
            }
            .padding(.horizontal, zoom.points(DashboardPanelMetrics.inset))
            .frame(height: zoom.points(DashboardPanelMetrics.headerHeight))
            .overlay(alignment: .bottom) {
                Divider()
                    .padding(.horizontal, zoom.points(DashboardPanelMetrics.inset))
                    .allowsHitTesting(false)
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(zoom.points(DashboardPanelMetrics.inset))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .nativeGroupBackground()
    }

    private func storageScopeButton(_ scope: Binding<DashboardStorageScope>) -> some View {
        let showsDisk = scope.wrappedValue == .disk
        let title = language.text(showsDisk ? "切换到目录" : "切换到内置启动磁盘")
        return Button {
            scope.wrappedValue = showsDisk ? .directory : .disk
        } label: {
            Image(systemName: showsDisk ? "internaldrive" : "folder")
                .font(zoom.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .opacity(0.6)
                .frame(width: zoom.points(22), height: zoom.points(22))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(language.text("当前视图"))
        .accessibilityValue(language.text(showsDisk ? "磁盘" : "目录"))
        .accessibilityHint(title)
        .accessibilityIdentifier("storage-scope")
    }

    @ViewBuilder private var panelTitle: some View {
        if let dashboardDragHandle {
            Label(title, systemImage: "line.3.horizontal")
                .labelStyle(.titleAndIcon)
                .font(zoom.callout.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: storageScope == nil ? .infinity : nil, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onDrag(dashboardDragHandle.begin)
                .help(language.text("拖到另一张卡的标题交换位置，拖到内容区边缘把两张卡排在一起。"))
                .accessibilityHint(language.text("拖动可重新排列面板"))
        } else {
            Text(title).font(zoom.callout.weight(.semibold)).lineLimit(1)
                .frame(maxWidth: storageScope == nil ? .infinity : nil, alignment: .leading)
        }
    }
}

extension PanelView where Trailing == Text {
    init(title: String, trailing: String, @ViewBuilder content: () -> Content) {
        self.init(title: title, trailing: { Text(trailing).font(.caption2).foregroundColor(.secondary) }, content: content)
    }
}

enum SpaceMapStyle: String {
    case bars, treemap
}

private struct MapItem: Identifiable {
    let id: String
    let name: String
    let result: SearchResult?
    let allocated: Int64
    let colorIndex: Int
    var historical: HistoricalDirectoryPage.Row?
}

// Previews never scroll or receive input. Build only the rows that can
// intersect the panel instead of installing another interactive scroll view.
private struct SwipePreviewRows<Item: Identifiable, Row: View>: View {
    @Environment(\.interfaceScale) private var zoom
    let rows: [Item]
    let minimumHeight: CGFloat
    let spacing: CGFloat
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        GeometryReader { geometry in
            let count = max(1, Int(ceil(geometry.size.height / zoom.points(minimumHeight))))
            VStack(spacing: zoom.points(spacing)) {
                ForEach(rows.prefix(count)) { item in row(item) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .clipped()
        .drawingGroup()
    }
}

private struct SpaceBarLabel: View, Equatable {
    static let nameColumn = FileColumn("name", 78)
    static let allocatedColumn = FileColumn("allocated", 64)
    static let shareColumn = FileColumn("share", 40)
    static let spacing: CGFloat = 5

    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let name: String
    let bytes: Int64
    let share: Double
    let color: Color
    let widths: FileColumnWidths
    var historical: HistoricalDirectoryPage.Row?
    var shareAvailable = true

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.bytes == rhs.bytes && lhs.share == rhs.share && lhs.color == rhs.color
            && lhs.widths == rhs.widths && lhs.historical == rhs.historical && lhs.shareAvailable == rhs.shareAvailable
    }

    private func width(_ column: FileColumn) -> CGFloat {
        zoom.points(widths.width(column.id, fallback: column.width))
    }

    var body: some View {
        HStack(spacing: zoom.points(Self.spacing)) {
            Text(name)
                .lineLimit(1).truncationMode(.middle)
                .frame(width: width(Self.nameColumn), alignment: .leading)
            GeometryReader { geometry in
                Capsule().fill(.quaternary.opacity(0.3))
                Capsule().fill(color).frame(width: geometry.size.width * min(1, share))
            }
            .frame(height: zoom.points(7))
            Text(historical.map { row in
                row.estimatedBytes.map { language.text("约 \(language.bytes($0))") } ?? language.text("无法估算")
            } ?? language.bytes(bytes)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: width(Self.allocatedColumn), alignment: .trailing)
            Text(!shareAvailable || historical != nil && historical?.estimatedBytes == nil ? "—" : UIFormat.percent(share))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: width(Self.shareColumn), alignment: .trailing)
        }
        .font(zoom.caption2)
    }
}

// Only disk content needs the capacity sampler. Keeping the observation here
// prevents a volume sample from invalidating all three folder panels.
private struct DiskReportContent<Content: View>: View {
    @ObservedObject var history: VolumeHistoryModel
    let interval: ChangeInterval
    var historical = false
    var historicalReport: VolumeCapacityReport?
    @ViewBuilder var content: (VolumeCapacityReport?) -> Content

    var body: some View {
        content(historical ? historicalReport : history.reports[interval])
    }
}

struct SpaceMapView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let volumeHistory: VolumeHistoryModel
    @Binding var style: SpaceMapStyle
    let swipeUpdates: AnyPublisher<DirectorySwipeUpdate, Never>
    let scope: Binding<DashboardStorageScope>?
    @Binding var minimumMB: Int
    var timelineSelection: TimelineSelection?
    var timelinePage: HistoricalDirectoryPage?
    var historicalNavigation: HistoricalDirectoryActions?
    var timelineDiskReport: VolumeCapacityReport?
    private var minimumAllocated: Int64 { Int64(minimumMB) * 1_000_000 }
    private var footerHeight: CGFloat { zoom.points(22) }
    @State private var otherProjectsPath: String?
    @State private var showsProjectSheet = false
    @State private var showsAllDetailItems = false
    @State private var historicalProjectsOverride: Bool?
    @State private var hoveredItemID: String?
    private var summary: SpaceMapSummary { model.mapSummary(minimumAllocated: minimumAllocated) }

    private var showsDisk: Bool { scope?.wrappedValue != .directory }
    private var historical: Bool { timelineSelection != nil && !showsDisk }
    private var showsHistoricalProjects: Bool { historicalProjectsOverride ?? (otherProjectsPath == model.currentDirectoryPath) }
    private var historicalItems: [MapItem] {
        (timelinePage?.children ?? []).enumerated().map { index, row in
            MapItem(id: row.path, name: PathRules.name(of: row.path), result: nil,
                    allocated: row.estimatedBytes ?? 0, colorIndex: index, historical: row)
        }
    }

    private func items(from summary: SpaceMapSummary) -> [MapItem] {
        var result = summary.leading.enumerated().map { index, result in
            MapItem(id: result.id, name: result.metadata.name, result: result, allocated: result.displayAllocatedSize, colorIndex: index)
        }
        if summary.otherCount > 0 {
            result.append(MapItem(
                id: "__other__",
                name: language.text("其他"),
                result: nil,
                allocated: summary.otherAllocated,
                colorIndex: result.count
            ))
        }
        return result
    }

    private var colors: [Color] {
        [.blue, .teal, .indigo, .brown, .gray, .mint, .purple, .secondary]
    }

    var body: some View {
        DashboardSwipePanel(model: model, swipeUpdates: swipeUpdates, title: language.text("空间分布"),
                            storageScope: scope, allowsSwipe: !showsDisk, historicalNavigation: historicalNavigation,
                            trailing: {
            if !showsDisk {
                if let historicalNavigation {
                    DirectoryNavigationButtons(canGoBack: historicalNavigation.canGoBack,
                                               canGoForward: historicalNavigation.canGoForward,
                        goBack: { historicalNavigation.follow(.back) },
                        goForward: { historicalNavigation.follow(.forward) })
                } else {
                    DirectoryNavigationButtons(model: model)
                }
                Picker(language.text("空间分布显示方式"), selection: $style) {
                    Text(language.text("横条")).tag(SpaceMapStyle.bars)
                    Text(language.text("矩形树图")).tag(SpaceMapStyle.treemap)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .controlSize(zoom.smallControl)
                .fixedSize()
                .accessibilityIdentifier("space-map-style")
                .help(language.text("按当前目录的分配量显示空间占比"))
            }
        }) {
            Group {
                if showsDisk {
                    DiskReportContent(history: volumeHistory, interval: model.changeInterval,
                                      historical: timelineSelection != nil, historicalReport: timelineDiskReport) { volume in
                        if let volume {
                            DiskSpaceDistribution(report: volume)
                        } else {
                            Text(language.text(timelineSelection == nil ? "磁盘容量历史积累中" : "此区间无历史读数"))
                                .font(zoom.caption2).foregroundStyle(.secondary)
                        }
                    }
                } else if historical {
                    historicalMap
                } else if otherProjectsPath == model.currentDirectoryPath {
                    detailsView(isSheet: false)
                } else if model.hasDirectoryContents {
                    directoryMap(summary, totals: model.currentDirectoryTotals,
                                 changes: style == .treemap ? model.directoryChanges : [:], isPreview: false)
                } else {
                    DirectoryMonitoringPlaceholder(isMonitoring: model.isMonitoring)
                }
            }
        } preview: { content in
            if let content {
                directoryMap(SpaceMapSummary(rows: content.rows, minimumAllocated: minimumAllocated),
                             totals: content.totals, changes: content.interval == model.changeInterval ? content.changes : [:],
                             isPreview: true)
            } else {
                DirectoryMonitoringPlaceholder(isMonitoring: model.isMonitoring)
            }
        }
        .sheet(isPresented: $showsProjectSheet) {
            detailsView(isSheet: true)
                .padding(zoom.points(FileListLayout.containerInset))
                .frame(minWidth: zoom.points(420), idealWidth: zoom.points(530), minHeight: zoom.points(300), idealHeight: zoom.points(420))
                .scaleAppSheet()
                .environment(\.dashboardDragHandle, nil)
        }
        .onChange(of: minimumAllocated) {
            hoveredItemID = nil
            showsAllDetailItems = false
        }
        .onChange(of: model.currentDirectoryPath) { resetProjectDetails() }
        .onChange(of: ObjectIdentifier(model)) { resetProjectDetails() }
        .onChange(of: style) { resetProjectDetails() }
        .onChange(of: showsDisk) { resetProjectDetails() }
        .onChange(of: historical) { hoveredItemID = nil; historicalProjectsOverride = nil }
    }

    private var historicalMap: some View {
        let all = historicalItems
        let items = all.filter { $0.historical?.estimatedBytes == nil || $0.allocated >= minimumAllocated }
        let measured = all.reduce(Int64(0)) { $0 + $1.allocated }
        let root = timelinePage?.directory.estimatedBytes
        let total = max(1, root ?? measured, measured)
        return VStack(alignment: .leading, spacing: zoom.points(7)) {
            Group {
                if style == .treemap && !showsHistoricalProjects && (root ?? measured) > 0 {
                    let leading = Array(items.filter { $0.allocated > 0 }.prefix(7))
                    let shown = leading.reduce(Int64(0)) { $0 + $1.allocated }
                    let other = max(measured, root ?? 0) - shown
                    let visible = other > 0 ? leading + [
                        MapItem(id: "__other__", name: language.text("其他"), result: nil, allocated: other, colorIndex: leading.count)
                    ] : leading
                    treemap(visible, total: total, changes: timelinePage?.change?.children ?? [:], isPreview: false)
                } else if (showsHistoricalProjects ? all : items).isEmpty {
                    Text(language.text("没有可显示的子目录")).font(zoom.caption).foregroundStyle(.secondary)
                } else {
                    barItems(showsHistoricalProjects ? all : items, total: total, isPreview: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack(spacing: zoom.points(8)) {
                Button(language.text(showsHistoricalProjects ? "返回图表" : "查看全部项目")) {
                    historicalProjectsOverride = !showsHistoricalProjects
                }
                .buttonStyle(PanelLinkStyle())
                Spacer(minLength: 0)
                if timelinePage?.estimateInterrupted == true {
                    Text(language.text("回推时段有记录缺口")).font(zoom.caption2).foregroundStyle(.secondary)
                } else if timelinePage?.coverageSummarized == true {
                    Text(language.text("历史覆盖不完整")).font(zoom.caption2).foregroundStyle(.secondary)
                        .help(language.text("历史只保留了覆盖缺口的汇总，无法确定具体目录。占用按已有记录估算。"))
                } else if timelinePage?.directory.detailsMissing != false || root.map({ measured > $0 }) == true || all.contains(where: { $0.historical?.detailsMissing == true }) {
                    Text(language.text("明细缺失")).font(zoom.caption2).foregroundStyle(.secondary)
                        .help(language.text("历史目录和文件清单可能缺失。"))
                }
                MinimumSizePicker(purpose: .spaceMap, minimumMB: $minimumMB)
            }
            .frame(height: footerHeight)
        }
    }

    private func resetProjectDetails() {
        showsProjectSheet = false
        otherProjectsPath = nil
        hoveredItemID = nil
    }

    private func directoryMap(_ summary: SpaceMapSummary, totals: DirectoryTotals?,
                              changes: [String: Int64], isPreview: Bool) -> some View {
        VStack(alignment: .leading, spacing: zoom.points(7)) {
            mapPlot(summary, totals: totals, changes: changes, isPreview: isPreview)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if isPreview {
                Color.clear.frame(height: footerHeight)
            } else {
                projectsFooter
            }
        }
    }

    @ViewBuilder private func mapPlot(_ summary: SpaceMapSummary, totals: DirectoryTotals?,
                                      changes: [String: Int64], isPreview: Bool) -> some View {
        if summary.ordered.isEmpty {
            Text(language.text(totals == nil ? "暂无目录数据" : "当前目录为空"))
                .font(zoom.caption2).foregroundStyle(.secondary)
        } else {
            let total = max(1, totals?.allocatedSize ?? 0)
            if style == .bars {
                if summary.visible.isEmpty && summary.hiddenCount > 0 {
                    Text(language.text("没有符合显示门槛的项目"))
                        .font(zoom.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    bars(summary, total: total, isPreview: isPreview)
                }
            } else {
                treemap(items(from: summary), total: total, changes: changes, isPreview: isPreview)
            }
        }
    }

    private func trackHover(_ id: String, hovering: Bool) {
        if hovering { hoveredItemID = id }
        else if hoveredItemID == id { hoveredItemID = nil }
    }

    private var footerItem: (name: String, bytes: Int64, result: SearchResult?)? {
        guard let id = hoveredItemID ?? model.locatedPath else { return nil }
        if style == .treemap, let item = items(from: summary).first(where: { $0.id == id }) {
            return (item.name, item.allocated, item.result)
        }
        return summary.visible.first(where: { $0.id == id }).map {
            ($0.metadata.name, $0.displayAllocatedSize, $0)
        }
    }

    private var projectsFooter: some View {
        HStack(spacing: zoom.points(8)) {
            Button(language.text("查看全部项目")) {
                showsAllDetailItems = false
                showsProjectSheet = true
            }
            .buttonStyle(PanelLinkStyle())
            .fixedSize()
            Spacer(minLength: 0)
            if let item = footerItem {
                let size = language.bytes(item.bytes)
                HStack(spacing: zoom.points(4)) {
                    Text(item.name).truncationMode(.middle).minimumScaleFactor(0.8)
                    Text("·")
                    Text(size).monospacedDigit().fixedSize()
                }
                .font(zoom.caption2).lineLimit(1)
                .foregroundStyle(.secondary)
                .help(item.name + " · " + size)
                .pathContextMenu(for: item.result?.metadata, model: model)
            } else if summary.hiddenCount > 0 {
                Text(language.text("已隐藏 \(summary.hiddenCount) 项 · 共 \(language.bytes(summary.hiddenAllocated))"))
                    .font(zoom.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            MinimumSizePicker(purpose: .spaceMap, minimumMB: $minimumMB)
        }
        .frame(height: footerHeight)
    }

    @ViewBuilder private func hiddenItemsFooter(_ showsAll: Binding<Bool>) -> some View {
        if summary.hiddenCount > 0 {
            HStack(spacing: zoom.points(5)) {
                Text(language.text(showsAll.wrappedValue ? "已显示全部项目" : "已隐藏 \(summary.hiddenCount) 项 · 共 \(language.bytes(summary.hiddenAllocated))"))
                    .foregroundStyle(.secondary).lineLimit(1)
                Button(language.text(showsAll.wrappedValue ? "使用门槛" : "显示全部")) { showsAll.wrappedValue.toggle() }
                    .buttonStyle(PanelLinkStyle())
                    .fixedSize()
            }
            .font(zoom.caption2)
        }
    }

    private func bars(_ summary: SpaceMapSummary, total: Int64, isPreview: Bool) -> some View {
        let leadingColors = Dictionary(uniqueKeysWithValues: summary.leading.enumerated().map { ($0.element.id, $0.offset) })
        return barRows(summary.visible, total: total, isPreview: isPreview) { row in
            MapItem(id: row.id, name: row.metadata.name, result: row,
                    allocated: row.displayAllocatedSize, colorIndex: leadingColors[row.id] ?? colors.count - 1)
        }
    }

    private func barItems(_ items: [MapItem], total: Int64, isPreview: Bool) -> some View {
        barRows(items, total: total, isPreview: isPreview) { $0 }
    }

    private func openHistory(_ path: String) { historicalNavigation?.open(path) }

    private func barRows<Row: Identifiable>(_ rows: [Row], total: Int64, isPreview: Bool,
                                            itemForRow: @escaping (Row) -> MapItem) -> some View {
        let palette = colors
        let columns = [SpaceBarLabel.nameColumn, SpaceBarLabel.allocatedColumn, SpaceBarLabel.shareColumn]
        return FileColumnSizing("space-map-bars", columns: columns, reserved: 3 * SpaceBarLabel.spacing) { layout in
            let label = { (item: MapItem) in
                SpaceBarLabel(name: item.name, bytes: item.allocated, share: Double(item.allocated) / Double(total),
                              color: palette[item.colorIndex % palette.count],
                              widths: layout.widths, historical: item.historical,
                              shareAvailable: !historical || timelinePage?.directory.estimatedBytes != nil).equatable()
            }
            if isPreview {
                SwipePreviewRows(rows: rows, minimumHeight: 14, spacing: 4) { label(itemForRow($0)) }
            } else {
                ScrollView {
                    LazyVStack(spacing: zoom.points(4)) {
                        ForEach(rows) { row in
                            let item = itemForRow(row)
                            Button {
                                guard startsBrowseClick() else { return }
                                if let result = item.result { model.select(result.metadata) }
                                else if item.historical != nil {
                                    openHistory(item.id)
                                }
                            } label: {
                                label(item)
                            }
                            .buttonStyle(BrowseButtonStyle(selected: model.locatedPath == item.id))
                            .onHover { trackHover(item.id, hovering: $0) }
                            .pathContextMenu(for: item.result?.metadata, model: model)
                            .help(item.historical?.detailsMissing == true ? item.name + "\n" + language.text("明细缺失") : item.name)
                            .accessibilityHint(item.historical?.detailsMissing == true ? language.text("明细缺失") : "")
                            .accessibilityIdentifier("space-map-bar")
                        }
                    }
                    .overlay {
                        HStack(spacing: zoom.points(SpaceBarLabel.spacing)) {
                            layout.resizeRegion(SpaceBarLabel.nameColumn, zoom: zoom, edge: .trailing)
                            Color.clear.allowsHitTesting(false)
                            layout.resizeRegion(SpaceBarLabel.allocatedColumn, zoom: zoom)
                            layout.resizeRegion(SpaceBarLabel.shareColumn, zoom: zoom)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func treemap(_ items: [MapItem], total: Int64, changes: [String: Int64],
                                     isPreview: Bool) -> some View {
        let visible = items.filter { $0.allocated > 0 }
        if visible.isEmpty {
            Text(language.text("当前目录没有已分配空间"))
                .font(zoom.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            GeometryReader { geometry in
                let bounds = CGRect(origin: .zero, size: geometry.size)
                let rectangles = SpaceTreemapLayout.rectangles(for: visible.map { Double($0.allocated) }, in: bounds)
                let tiles = Array(zip(visible, rectangles))
                ZStack(alignment: .topLeading) {
                    ForEach(tiles, id: \.0.id) { item, rectangle in
                        if rectangle.width > 1 && rectangle.height > 1 {
                            tile(item, size: rectangle.size, total: total, delta: changes[item.id] ?? 0,
                                 isPreview: isPreview)
                                .frame(width: rectangle.width - 1, height: rectangle.height - 1)
                                .position(x: rectangle.midX, y: rectangle.midY)
                        }
                    }
                }
                .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
            }
        }
    }

    private func tile(_ item: MapItem, size: CGSize, total: Int64, delta: Int64, isPreview: Bool) -> some View {
        let tint: Color = delta > 0 ? .orange : .green
        let shape = RoundedRectangle(cornerRadius: 3)
        let allocated = item.historical == nil ? language.bytes(item.allocated) : language.text("约 \(language.bytes(item.allocated))")
        let share = !historical || timelinePage?.directory.estimatedBytes != nil
            ? UIFormat.percent(Double(item.allocated) / Double(total)) : nil
        let details = item.historical?.detailsMissing == true ? [language.text("明细缺失")] : []
        let values = [allocated] + (share.map { [$0] } ?? []) + (delta == 0 ? [] : [language.signedBytes(delta)]) + details
        let selected = !isPreview && model.locatedPath == item.id
        return Button {
            guard startsBrowseClick() else { return }
            if let result = item.result { model.select(result.metadata) }
            else if item.historical != nil { openHistory(item.id) }
            else if historical { historicalProjectsOverride = true }
            else {
                hoveredItemID = nil
                showsAllDetailItems = false
                otherProjectsPath = model.currentDirectoryPath
            }
        } label: {
            shape.fill(colors[item.colorIndex % colors.count].opacity(0.24))
            .overlay {
                if selected { shape.strokeBorder(Color.accentColor, lineWidth: 3) }
                else if delta != 0 { shape.strokeBorder(tint, lineWidth: 2) }
            }
            .overlay(alignment: .bottomLeading) {
                if size.width >= zoom.points(36) && size.height >= zoom.points(21) {
                    VStack(alignment: .leading, spacing: zoom.points(2)) {
                        Text(item.name).font(zoom.caption.weight(.semibold)).truncationMode(.middle)
                        if size.height >= zoom.points(39) {
                            Text(allocated).font(zoom.caption2)
                        }
                        if delta != 0 && size.height >= zoom.points(54) {
                            Text(language.signedBytes(delta)).font(zoom.caption2.weight(.semibold)).foregroundStyle(tint)
                        }
                    }
                    .lineLimit(1)
                    .padding(zoom.points(5))
                }
            }
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(BrowseButtonStyle(selected: selected))
        .help(details.isEmpty ? item.name : item.name + "\n" + language.text("明细缺失"))
        .onHover { if !isPreview { trackHover(item.id, hovering: $0) } }
        .accessibilityLabel(item.name)
        .accessibilityValue(values.joined(separator: "，"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .pathContextMenu(for: item.result?.metadata, model: model)
    }

    private func detailsView(isSheet: Bool) -> some View {
        let title = language.text(isSheet ? "项目明细" : "其他项目")
        let rows = isSheet ? (showsAllDetailItems ? summary.ordered : summary.visible)
            : summary.otherRows(includesHidden: showsAllDetailItems)
        return VStack(alignment: .leading, spacing: zoom.points(5)) {
            SpaceMapDetailsView(title: title, rows: rows, model: model, isSheet: isSheet,
                                hasFilteredItems: !showsAllDetailItems && summary.hiddenCount > 0,
                                close: resetProjectDetails)
            hiddenItemsFooter($showsAllDetailItems)
        }
        .padding(.horizontal, isSheet ? 0 : zoom.points(FileListLayout.containerInset - DashboardPanelMetrics.inset))
    }

}

private struct DirectoryMonitoringPlaceholder: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    var isMonitoring = false
    var didReadDirectory = false

    private var message: String.LocalizationValue {
        if !isMonitoring { return "开始监控后显示目录数据" }
        return didReadDirectory ? "暂无目录数据" : "正在读取目录数据"
    }

    var body: some View {
        Text(language.text(message))
            .font(zoom.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ChangeView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Bindable var model: IndexViewModel
    let volumeHistory: VolumeHistoryModel
    let scope: Binding<DashboardStorageScope>?
    @Binding var preferences: DashboardViewPreferences
    @Binding var inspection: TrendInspection
    let loadingSelection: Bool
    var presentedSelection: TimelineSelection?
    var timelinePage: HistoricalDirectoryPage?
    var historicalOccupancy: HistoricalOccupancy = .unavailable
    var historicalDirectory: String?
    var historicalTrend: ActivityTrendHistory?
    var showHistoricalAnalysis: () -> Void = {}
    var openHistorical: (String) -> Void = { _ in }
    var timelineDiskReport: VolumeCapacityReport?
    @State private var showsHistory = false
    @State private var statuses: [String: ActivityPathStatus] = [:]

    private var showsDisk: Bool {
        scope?.wrappedValue != .directory
    }

    static func highlights(_ changes: [String: Int64]) -> [(path: String, delta: Int64)] {
        typealias Entry = (path: String, delta: Int64)
        var growth: [Entry] = [], shrinkage: [Entry] = []
        func insert(_ entry: Entry, into list: inout [Entry]) {
            func precedes(_ other: Entry) -> Bool {
                if entry.delta != other.delta { return entry.delta.magnitude > other.delta.magnitude }
                return entry.delta > 0 ? entry.path < other.path : entry.path > other.path
            }
            if list.count == 2 && !precedes(list[1]) { return }
            if list.count == 2 { list.removeLast() }
            if let first = list.first, precedes(first) { list.insert(entry, at: 0) }
            else { list.append(entry) }
        }
        for (path, delta) in changes where delta != 0 {
            if delta > 0 { insert((path, delta), into: &growth) }
            else { insert((path, delta), into: &shrinkage) }
        }
        return growth + shrinkage
    }

    var body: some View {
        let changes = showsDisk ? [] : Self.highlights(presentedSelection == nil ? model.directoryChanges : timelinePage?.change?.children ?? [:])
        let livePaths = showsDisk || presentedSelection != nil ? [] : changes.map(\.path)
        return panel(changes: changes)
            .task(id: livePaths) {
                guard !livePaths.isEmpty else { return }
                let resolved = await model.activityPaths(livePaths, includeHistory: false)
                if !Task.isCancelled { statuses = resolved }
            }
    }

    private func panel(changes: [(path: String, delta: Int64)]) -> some View {
        PanelView(title: language.text("实时变化"), storageScope: scope, trailing: {
            if loadingSelection {
                ProgressView().controlSize(.small).help(language.text("正在载入历史"))
            }
            if showsDisk || model.canBrowseIndex {
                IntervalPicker(interval: $model.changeInterval)
            }
        }) {
            if !showsDisk && !model.canBrowseIndex {
                DirectoryMonitoringPlaceholder()
            } else {
                GeometryReader { geometry in
                    let height = min(zoom.points(300), max(zoom.points(108), geometry.size.height * 0.58))
                    ScrollView {
                        if showsDisk {
                            DiskReportContent(history: volumeHistory, interval: model.changeInterval) { live in
                                if let live {
                                    chartAndChanges {
                                        VolumeUsageSection(liveReport: live, history: volumeHistory, plotHeight: height,
                                                           initialMB: preferences.stableTrendAxis ? $preferences.diskRangeMB : nil,
                                                           inspection: $inspection, presented: presentedSelection,
                                                           selectedReport: timelineDiskReport)
                                            .id(model.changeInterval)
                                    } changes: {
                                        if let report = presentedSelection == nil ? live : timelineDiskReport {
                                            VolumeChangeHighlight(report: report)
                                        }
                                    }
                                } else {
                                    if inspection.selection != nil || inspection.viewport.historical != nil {
                                        TrendBackToLiveButton { inspection.reset() }
                                            .font(zoom.caption2)
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                    }
                                    Text(language.text("磁盘容量历史积累中"))
                                        .font(zoom.caption2).foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            chartAndChanges {
                                TrendView(model: model, plotHeight: height,
                                          initialMB: preferences.stableTrendAxis ? $preferences.folderRangeMB : nil,
                                          inspection: $inspection, presentedInspection: presentedSelection,
                                          historicalDirectory: historicalDirectory, historicalTrend: historicalTrend) { fileSummary }
                                    .id(model.trendIdentity)
                            } changes: {
                                fileChanges(changes)
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showsHistory) {
            ActivityBrowser(model: model, directory: model.currentDirectoryPath)
                .scaleAppSheet()
                .environment(\.dashboardDragHandle, nil)
        }
    }

    private func chartAndChanges<Chart: View, Changes: View>(@ViewBuilder chart: () -> Chart,
                                                            @ViewBuilder changes: () -> Changes) -> some View {
        VStack(alignment: .leading, spacing: zoom.points(5)) {
            chart()
            Divider().padding(.vertical, zoom.points(4))
                .accessibilityIdentifier("change-chart-divider")
            changes()
        }
    }

    @ViewBuilder private var fileSummary: some View {
        if let selected = presentedSelection {
            let change = timelinePage?.change
            let net = change?.coverage.from == nil ? nil : change?.net
            let size: String = switch historicalOccupancy {
            case .directory(let bytes): language.text("约 \(language.bytes(bytes))")
            case .children(let bytes, _, _): language.text("子目录小计约 \(language.bytes(bytes))")
            case .unavailable: language.text("无法估算")
            }
            let date = timelinePage?.at.map { language.text("估算时间 \(timelineDate($0))") }
            let coverage: String? = if timelinePage?.estimateInterrupted == true {
                language.text("回推时段有记录缺口")
            } else if timelinePage?.coverageSummarized == true {
                language.text("历史覆盖不完整")
            } else { nil }
            let detail = [date, size, coverage].compactMap { $0 }.joined(separator: " · ")
            let notes = timelineNotes(selection: selected, detail: detail)
            TrendChartSummary(detail: detail, help: notes, expandedDetail: notes == detail ? nil : notes) {
                HStack(spacing: zoom.points(5)) {
                    Text(language.text("目录净变化")).font(zoom.caption2).foregroundStyle(.secondary)
                    Text(net.map(language.signedBytes) ?? "—")
                        .font(zoom.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(MetricView.changeTint(net ?? 0))
                }
                .lineLimit(1)
            }
        } else {
            liveFileSummary
        }
    }

    private func timelineDate(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: language.locale))
    }

    private func timelineNotes(selection: TimelineSelection, detail: String) -> String {
        let coverage = timelinePage?.change?.coverage
        var notes = [detail]
        if case .range(let range) = selection {
            let start = timelineDate(coverage?.from ?? range.lowerBound)
            let end = timelineDate(coverage?.through ?? range.upperBound)
            notes.append(language.text(coverage?.from == nil ? "选择时间 \(start) 至 \(end)" : "按保留记录统计 \(start) 至 \(end)"))
        }
        if coverage?.incomplete == true { notes.append(language.text("统计时段含监控中断或覆盖缺失，变化可能不完整。")) }
        if coverage?.limited == true { notes.append(language.text("部分变化仅保留汇总，文件明细可能缺失。")) }
        if timelinePage?.coverageSummarized == true && timelinePage?.estimateInterrupted != true {
            notes.append(language.text("历史只保留了覆盖缺口的汇总，无法确定具体目录。占用按已有记录估算。"))
        }
        return notes.joined(separator: "\n")
    }

    private var liveFileSummary: some View {
        let probed = model.activitySources[ActivitySource.allocationProbe.rawValue] ?? 0
        let restricted = model.activitySources[ActivitySource.restricted.rawValue] ?? 0
        let reconciled = model.activityCorrection - probed
        let shared = model.activitySources[ActivityReport.sharedAllocationKey] ?? 0
        let sources = [
            (language.text("对账"), reconciled),
            (language.text("复测"), probed),
            (language.text("受限"), restricted),
            (language.text("可能共享"), shared)
        ].compactMap { label, bytes in
            bytes == 0 ? nil : label + " " + language.signedBytes(bytes)
        }
        let detail = sources.isEmpty ? nil : sources.joined(separator: " · ")
        let notes = [
            model.pastCoverageIncomplete ? language.text("区间覆盖不完整")
                : (model.uncoveredPaths.isEmpty ? nil : language.text("当前目录含未覆盖路径")),
            model.activityGap ? language.text("区间含监控中断") : nil,
            model.activityLimited ? language.text("部分明细已汇总") : nil,
            reconciled == 0 ? nil : language.text("其中对账补齐 \(language.signedBytes(reconciled))"),
            probed == 0 ? nil : language.text("复测发现 \(language.signedBytes(probed))"),
            restricted == 0 ? nil : language.text("受限目录 \(language.signedBytes(restricted))"),
            shared == 0 ? nil : language.text("涉及可能共享块的文件 \(language.signedBytes(shared))")
        ].compactMap { $0 }
        let help = notes.joined(separator: "\n")
        let expanded = notes + (probed == 0 ? [] : [language.text("复测差额计入发现时刻，实际变化可能发生在两次读取之间。")])
            + (shared == 0 ? [] : [language.text("共享文件按路径记录，物理空间变化请查看磁盘统计。")])
            + Array(model.uncoveredPaths.prefix(20))
        return TrendChartSummary(detail: detail, help: help,
                                 expandedDetail: expanded.isEmpty ? nil : expanded.joined(separator: "\n")) {
            HStack(spacing: zoom.points(5)) {
                Text(language.text("目录净变化")).font(zoom.caption2).foregroundStyle(.secondary)
                Text(model.intervalAvailable ? language.signedBytes(model.intervalChangeBytes) : "—")
                    .font(zoom.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(MetricView.changeTint(model.intervalChangeBytes))
                    .layoutPriority(1)
                if !model.hasFullChangeHistory {
                    Text(language.text("历史积累中")).font(zoom.caption2).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        }
    }

    @ViewBuilder private func fileChanges(_ changes: [(path: String, delta: Int64)]) -> some View {
        HStack {
            Text(language.text("增长与缩小")).font(zoom.caption2).foregroundStyle(.secondary)
            Spacer()
            Button(language.text("查看全部变化")) {
                if presentedSelection != nil { showHistoricalAnalysis() } else { showsHistory = true }
            }
                .buttonStyle(PanelLinkStyle())
        }
        if presentedSelection == nil ? !model.intervalAvailable : timelinePage?.change?.coverage.from == nil {
            Text(language.text("此区间无历史读数")).font(zoom.caption2).foregroundStyle(.secondary)
        } else if changes.isEmpty {
            Text(language.text("此区间暂无空间变化")).font(zoom.caption2).foregroundStyle(.secondary)
        } else {
            ForEach(changes, id: \.path) { path, delta in
                ActivityPathRow(path: path, delta: delta, status: statuses[path], model: model,
                                openDirectory: { path in
                                    if presentedSelection != nil { openHistorical(path) } else { model.openDirectory(path) }
                                }, locate: { metadata in
                                    if presentedSelection == nil { model.locate(metadata) }
                                },
                                selected: presentedSelection == nil && model.locatedPath == path,
                                isHistoricalDirectory: presentedSelection.map { _ in
                                    timelinePage?.change?.directories?.contains(path) == true
                                })
            }
        }
    }
}

extension FileSearchScope {
    func summary(count: Int, loading: Bool, language: InterfaceLanguage) -> String {
        let scope = language.text(label)
        if loading { return language.text("\(scope) · 正在搜索…") }
        if count == IndexStore.activeSearchLimit {
            return language.text("\(scope) · 已显示 \(count) 项（上限）")
        }
        return language.text("\(scope) · 已显示 \(count) 项")
    }
}

struct DirectoryTableView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let volumeHistory: VolumeHistoryModel
    var swipeUpdates = Empty<DirectorySwipeUpdate, Never>().eraseToAnyPublisher()
    var storageScope: Binding<DashboardStorageScope>? = nil
    var directoryMode: Binding<DirectoryTableMode> = .constant(.contents)
    var rapidChangeThreshold: Binding<RapidChangeThreshold> = .constant(.mb500)
    var rapidChangeDirection: Binding<RapidChangeDirection> = .constant(.all)
    var rapidChangeDepth: Binding<RapidDepth> = .constant(.smart)
    var rapidChangeSort: Binding<RapidChangeSort> = .constant(RapidChangeSort())
    var analysisSort: Binding<RapidChangeSort> = .constant(RapidChangeSort())
    var selection: TimelineSelection?
    var historicalNavigation: HistoricalDirectoryActions?
    var timelinePage: HistoricalDirectoryPage?
    var historicalMode: Binding<DirectoryTableMode?> = .constant(nil)
    var timelineFailed = false
    var timelineDiskReport: VolumeCapacityReport?

    var analysisSettings: Binding<AnalysisOptions> = .constant(AnalysisOptions())
    var historicalAnalysis: HistoricalAnalysisPresentation?

    @State private var rapidScroll = RapidScrollState()
    @State private var pendingScroll: RapidFileVisit?

    private var path: String { historicalNavigation?.path ?? model.currentDirectoryPath }
    private var historyCoverage: TimelineCoverage? { timelinePage?.change?.coverage }
    private func openHistory(_ path: String) { historicalNavigation?.open(path) }

    // Keep the global dashboard preference intact during the temporary visit.
    private var displayedMode: Binding<DirectoryTableMode> {
        Binding(get: {
                    if selection != nil, let mode = historicalMode.wrappedValue { return mode }
                    return model.rapidFileVisit == nil ? directoryMode.wrappedValue : .contents
                },
                set: { value in
                    if selection != nil { historicalMode.wrappedValue = value; return }
                    model.endRapidFileVisit()
                    pendingScroll = nil
                    directoryMode.wrappedValue = value
                })
    }

    private func showFiles(_ path: String) {
        let position = rapidScroll.position()
        let mode = directoryMode.wrappedValue
        let sort = mode == .analysis ? analysisSort.wrappedValue : rapidChangeSort.wrappedValue
        model.openRapidFiles(RapidFileVisit(directory: model.currentDirectoryPath, interval: model.changeInterval,
                                            threshold: rapidChangeThreshold.wrappedValue,
                                            direction: rapidChangeDirection.wrappedValue, depth: rapidChangeDepth.wrappedValue,
                                            sort: sort, topRow: position.row, openedRow: path,
                                            rowFraction: position.fraction, mode: mode))
    }

    private var returnButton: some View {
        let title = language.text("返回快速变化")
        return Button {
            model.returnToRapidChanges { visit in
                rapidChangeThreshold.wrappedValue = visit.threshold
                rapidChangeDirection.wrappedValue = visit.direction
                rapidChangeDepth.wrappedValue = visit.depth
                if visit.mode == .analysis { analysisSort.wrappedValue = visit.sort }
                else { rapidChangeSort.wrappedValue = visit.sort }
                directoryMode.wrappedValue = visit.mode
                pendingScroll = visit
            }
        } label: {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: "arrow.uturn.backward").fixedSize()
                Image(systemName: "arrow.uturn.backward")
            }
            .font(zoom.caption)
            .padding(.horizontal, zoom.points(5))
            .frame(minHeight: zoom.points(20))
        }
        .buttonStyle(BrowseButtonStyle())
        .foregroundStyle(Color.accentColor)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("return-to-rapid-changes")
    }

    private func sortButton(_ field: DirectorySort, showsRapid: Bool, historical: Bool = false) -> some View {
        let active = showsRapid ? rapidChangeSort.wrappedValue.field : model.tableSortField
        let ascending = showsRapid ? rapidChangeSort.wrappedValue.ascending : model.tableAscending
        let arrow = active == field ? (ascending ? " ↑" : " ↓") : ""
        return Button(language.text(field.label) + arrow) {
            if showsRapid {
                rapidChangeSort.wrappedValue.select(field)
            } else {
                model.sort(by: field)
            }
        }
        .buttonStyle(BrowseButtonStyle())
        .disabled(historical && field != .name && field != .allocated && field != .change)
        .help(language.text("按\(language.text(field.label))排序"))
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < zoom.points(480)
            let isSearching = storageScope == nil && !model.query.isEmpty
            let showsDisk = !isSearching && storageScope?.wrappedValue != .directory
            let showsAnalysis = !showsDisk && !isSearching && displayedMode.wrappedValue == .analysis
            let showsRapid = !showsDisk && !isSearching && displayedMode.wrappedValue == .rapidChanges
            let total = max(1, isSearching ? model.totals.allocatedSize : model.currentDirectoryTotals?.allocatedSize ?? 0)
            DashboardSwipePanel(model: model, swipeUpdates: swipeUpdates,
                                title: isSearching ? language.text("搜索结果")
                                    : language.text(showsDisk ? "容量变化" : "当前目录与变化"),
                                storageScope: storageScope,
                                allowsSwipe: !showsDisk && !isSearching, usesVisitHistory: showsRapid || showsAnalysis,
                                historicalNavigation: historicalNavigation, trailing: {
                if storageScope?.wrappedValue == .directory || selection != nil {
                    if !showsDisk, let historicalNavigation {
                        DirectoryNavigationButtons(canGoBack: historicalNavigation.canGoBack,
                                                   canGoForward: historicalNavigation.canGoForward,
                            goBack: { historicalNavigation.follow(.back) },
                            goForward: { historicalNavigation.follow(.forward) })
                    } else if selection == nil {
                        if model.openingDirectory != nil {
                            ProgressView().controlSize(.small).help(language.text("正在打开目录…"))
                        } else if model.directoryOpenFailed {
                            Text(language.text("暂时无法打开目录")).font(zoom.caption2).foregroundStyle(.secondary)
                        }
                        if model.rapidFileVisit != nil { returnButton }
                        DirectoryNavigationButtons(model: model)
                    }
                    if !showsDisk {
                        Picker(language.text("目录面板模式"), selection: displayedMode) {
                        Text(language.text("目录列表")).tag(DirectoryTableMode.contents)
                        Text(language.text("快速变化")).tag(DirectoryTableMode.rapidChanges)
                        Text(language.text("树形变化")).tag(DirectoryTableMode.analysis)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(zoom.smallControl)
                    .fixedSize()
                        .accessibilityIdentifier("directory-table-mode")
                    }
                }
                if isSearching {
                    Text(model.searchScope.summary(count: model.results.count, loading: model.isLoading, language: language))
                        .monospacedDigit()
                        .font(zoom.caption2).foregroundStyle(.secondary)
                }
            }) {
                if showsDisk {
                    DiskReportContent(history: volumeHistory, interval: model.changeInterval,
                                      historical: selection != nil, historicalReport: timelineDiskReport) { volume in
                        if let volume {
                            VolumeChangeTable(report: volume)
                        } else {
                            Text(language.text(selection == nil ? "磁盘容量历史积累中" : "此区间无历史读数"))
                                .font(zoom.caption).foregroundStyle(.secondary)
                        }
                    }
                } else if selection != nil || isSearching || model.hasDirectoryContents && model.currentDirectoryTotals != nil {
                    if showsAnalysis {
                        VStack(spacing: zoom.points(4)) {
                            DirectoryAnalysisView(model: model, threshold: rapidChangeThreshold.wrappedValue,
                                                  direction: rapidChangeDirection.wrappedValue, sort: analysisSort,
                                                  total: selection == nil ? total : timelinePage?.directory.estimatedBytes.map { max(1, $0) },
                                                  scroll: rapidScroll, pending: $pendingScroll,
                                                  showFiles: showFiles, historicalID: timelinePage?.analysisID,
                                                  historicalAnalysis: historicalAnalysis, historicalPath: selection == nil ? nil : path,
                                                  openHistorical: selection == nil ? nil : openHistory, settings: analysisSettings)
                                .id(ObjectIdentifier(model))
                            RapidChangeFilters(model: model, threshold: rapidChangeThreshold, direction: rapidChangeDirection,
                                               partialHistory: selection.map { _ in historyCoverage.map { $0.incomplete || $0.limited } ?? false })
                        }
                    } else if showsRapid {
                        VStack(spacing: zoom.points(4)) {
                            let threshold = rapidChangeThreshold.wrappedValue
                            let direction = rapidChangeDirection.wrappedValue
                            let depth = rapidChangeDepth.wrappedValue
                            RapidChangeList(model: model, threshold: threshold, direction: direction, depth: depth,
                                            sort: rapidChangeSort, historical: selection != nil) { page in
                                fileTable(page?.rows ?? [], changes: page?.changes ?? [:], compact: compact, isSearching: false,
                                          showsRapid: true, total: selection == nil ? total : max(1, timelinePage?.directory.estimatedBytes ?? 1),
                                          isPreview: false, other: page?.other ?? [], loadingRapid: selection == nil && page == nil,
                                          historical: selection != nil)
                            }
                            .id(model.trendIdentity + [String(threshold.rawValue), direction.rawValue, String(depth.rawValue)])
                            RapidChangeFilters(model: model, threshold: rapidChangeThreshold, direction: rapidChangeDirection,
                                               partialHistory: selection.map { _ in historyCoverage.map { $0.incomplete || $0.limited } ?? false })
                        }
                    } else {
                        fileTable(selection == nil ? model.tableResults : [], changes: isSearching ? [:] : model.directoryChanges,
                                  compact: compact, isSearching: isSearching, showsRapid: false,
                                  total: selection == nil ? total : max(1, timelinePage?.directory.estimatedBytes ?? 1),
                                  isPreview: false, historical: selection != nil)
                            .id(path)
                    }
                } else {
                    DirectoryMonitoringPlaceholder(isMonitoring: model.isMonitoring,
                                                   didReadDirectory: model.hasDirectoryContents)
                }
            } preview: { content in
                if showsRapid || showsAnalysis {
                    // A swipe preview has only immediate children. Never show those
                    // as deep matches or start a query for an uncommitted swipe.
                    ProgressView().controlSize(zoom.smallControl)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let content, let totals = content.totals {
                    let changes = content.interval == model.changeInterval ? content.changes : [:]
                    fileTable(model.tableRows(for: content), changes: changes, compact: compact, isSearching: false,
                              showsRapid: false, total: max(1, totals.allocatedSize), isPreview: true)
                } else {
                    DirectoryMonitoringPlaceholder(isMonitoring: model.isMonitoring, didReadDirectory: content != nil)
                }
            }
        }
    }

    @State private var tableResult: (query: HistoricalTableQuery, rows: [HistoricalTableQuery.Row]?)?

    private func fileTable(_ results: [SearchResult], changes: [String: Int64], compact: Bool, isSearching: Bool,
                           showsRapid: Bool, total: Int64, isPreview: Bool, other: Set<String> = [],
                           loadingRapid: Bool = false, historical: Bool = false) -> some View {
        let table = isSearching ? "file-search" : showsRapid ? "rapid-changes" : "file-contents"
        let columns = [DirectoryFileColumns.allocated]
            + (compact ? [] : [DirectoryFileColumns.share, DirectoryFileColumns.logical, DirectoryFileColumns.files])
            + [isSearching ? DirectoryFileColumns.location : DirectoryFileColumns.change]
        let rowIDs = showsRapid && !loadingRapid ? results.map(\.id) : []
        let query = historical ? timelinePage?.analysisID.map {
            HistoricalTableQuery(snapshot: $0, directory: path, interval: model.changeInterval.seconds,
                rapid: showsRapid, threshold: rapidChangeThreshold.wrappedValue, direction: rapidChangeDirection.wrappedValue,
                depth: rapidChangeDepth.wrappedValue, sort: showsRapid ? rapidChangeSort.wrappedValue :
                    RapidChangeSort(field: model.tableSortField, ascending: model.tableAscending))
        } : nil
        let loaded = query != nil && tableResult?.query == query
        let estimates = loaded ? tableResult?.rows ?? [] : []
        let readFailed = timelineFailed || (loaded && tableResult?.rows == nil)
        return FileColumnSizing(table, columns: columns, reserved: CGFloat(columns.count) * FileListLayout.columnSpacing) { layout in
            VStack(spacing: 0) {
                HStack(spacing: zoom.points(FileListLayout.columnSpacing)) {
                    sortButton(.name, showsRapid: showsRapid, historical: historical).frame(maxWidth: .infinity, alignment: .leading)
                    layout.heading(DirectoryFileColumns.allocated, zoom: zoom, resizable: !isPreview) {
                        sortButton(.allocated, showsRapid: showsRapid, historical: historical)
                    }
                    if !compact {
                        layout.heading(DirectoryFileColumns.share, zoom: zoom, resizable: !isPreview) {
                            Text(isSearching ? language.text("占根目录") : language.text("占比"))
                        }
                        layout.heading(DirectoryFileColumns.logical, zoom: zoom, resizable: !isPreview) {
                            sortButton(.logical, showsRapid: showsRapid, historical: historical)
                        }
                        layout.heading(DirectoryFileColumns.files, zoom: zoom, resizable: !isPreview) {
                            sortButton(.files, showsRapid: showsRapid, historical: historical)
                        }
                    }
                    if isSearching {
                        layout.heading(DirectoryFileColumns.location, zoom: zoom, resizable: !isPreview) { Text(language.text("位置")) }
                    } else {
                        layout.heading(DirectoryFileColumns.change, zoom: zoom, resizable: !isPreview) {
                            sortButton(.change, showsRapid: showsRapid, historical: historical)
                        }
                    }
                }
                .font(zoom.caption2)
                .foregroundStyle(.secondary)
                .frame(height: zoom.points(24))
                .background(.quaternary.opacity(0.12))
                Group {
                    if isPreview {
                        SwipePreviewRows(rows: results, minimumHeight: 21, spacing: 0) { result in
                            DirectoryRowView(result: result, model: model, compact: compact,
                                             share: min(1, Double(result.displayAllocatedSize) / Double(total)),
                                             delta: changes[result.id] ?? 0, isSelected: false,
                                             searchLocation: nil, searchHighlight: nil, widths: layout.widths, isPreview: true)
                        }
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    if historical {
                                        ForEach(estimates) { item in
                                            let row = item.estimate
                                            DirectoryRowView(result: nil, model: model, compact: compact,
                                                share: min(1, Double(row.estimatedBytes ?? 0) / Double(total)),
                                                delta: item.delta ?? 0, isSelected: false, searchLocation: nil, searchHighlight: nil,
                                                widths: layout.widths, isRemainder: item.remainder, showsRapid: showsRapid,
                                                estimate: row, historyRoot: path, openHistory: { destination in
                                                    if destination == path { historicalMode.wrappedValue = .analysis }
                                                    else { openHistory(destination) }
                                                },
                                                changeAvailable: item.delta != nil,
                                                shareAvailable: timelinePage?.directory.estimatedBytes != nil).equatable()
                                        }
                                    } else {
                                        ForEach(results) { result in
                                            let remainder = other.contains(result.id)
                                            DirectoryRowView(
                                                result: result, model: model, compact: compact,
                                                share: min(1, Double(result.displayAllocatedSize) / Double(total)),
                                                delta: changes[result.id] ?? 0,
                                                isSelected: model.locatedPath == result.id,
                                                searchLocation: isSearching ? model.relativePath(result.id) : nil,
                                                searchHighlight: isSearching ? model.searchHighlights[result.id] : nil,
                                                widths: layout.widths,
                                                isRemainder: remainder,
                                                showsRapid: showsRapid, showFiles: showsRapid ? showFiles : nil
                                            ).equatable()
                                        }
                                    }
                                }
                                .modifier(RapidScrollTracking(enabled: showsRapid && !loadingRapid && !historical,
                                                              state: rapidScroll, rows: rowIDs, proxy: proxy,
                                                              directory: model.currentDirectoryPath, pending: $pendingScroll))
                            }
                            .onChange(of: model.isLoading, initial: true) { _, loading in
                                if !loading, !showsRapid, let path = model.locatedPath { proxy.scrollTo(path, anchor: .center) }
                            }
                        }
                    }
                }
                .overlay(alignment: .topLeading) {
                    if historical {
                        if readFailed || loaded && estimates.isEmpty {
                            let message: String.LocalizationValue = readFailed ? "暂时无法读取历史目录占用"
                                : timelinePage?.at == nil ? "所选时间缺少可用于回推的记录。"
                                : showsRapid ? "没有达到门槛的目录" : "没有可显示的子目录"
                            Text(language.text(message)).font(zoom.caption).foregroundStyle(.secondary)
                                .padding(.top, zoom.points(5))
                        } else if !loaded {
                            ProgressView().controlSize(zoom.smallControl).frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else if loadingRapid {
                        ProgressView().controlSize(zoom.smallControl).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if results.isEmpty && (isPreview || !isSearching || !model.isLoading) {
                        Text(language.text(showsRapid ? "没有达到门槛的目录" : isSearching ? "没有匹配的文件" : "当前目录为空"))
                            .font(zoom.caption).foregroundStyle(.secondary).padding(.top, zoom.points(5))
                    }
                }
                .frame(minHeight: zoom.points(80), maxHeight: .infinity)
            }
        }
        .frame(minHeight: zoom.points(104))
        .task(id: query) {
            guard let query, let timelinePage else { return }
            let rows = try? await query.load(page: timelinePage, queries: model.queries)
            if !Task.isCancelled { tableResult = (query, rows) }
        }
        .id([table, historical ? timelinePage?.analysisID?.uuidString ?? "historical" : "live"])
    }

}

// Rows are a single line plus a bar, with no inter-row spacing. Track the
// first visible path and the fraction clipped off it. Scrolling only writes
// to this non-observable object, without rebuilding the list.
@MainActor final class RapidScrollState {
    var offset: CGFloat = 0
    var rows: [String] = []

    func position() -> (row: String?, fraction: CGFloat) {
        guard !rows.isEmpty else { return (nil, 0) }
        let index = min(Int(offset), rows.count - 1)
        return (rows[index], offset - CGFloat(index))
    }
}

struct RapidScrollTracking: ViewModifier {
    let enabled: Bool
    let state: RapidScrollState
    let rows: [String]
    let proxy: ScrollViewProxy
    let directory: String
    @Binding var pending: RapidFileVisit?
    private enum Target { case list }
    private struct Metrics: Equatable {
        let top, viewport, height: CGFloat
    }

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content
                .id(Target.list)
                .onChange(of: rows, initial: true) { _, value in state.rows = value }
                .onDisappear { state.rows = [] }
                .onGeometryChange(for: Metrics.self) { geometry in
                    let visible = geometry.bounds(of: .scrollView(axis: .vertical)) ?? .zero
                    return Metrics(top: visible.minY, viewport: visible.height, height: geometry.size.height)
                } action: { metrics in
                    guard metrics.height > 0, metrics.viewport > 0, !rows.isEmpty else { return }
                    let rowHeight = metrics.height / CGFloat(rows.count)
                    state.offset = max(0, metrics.top / rowHeight)
                    guard let visit = pending else { return }
                    pending = nil
                    guard visit.directory == directory, metrics.height > metrics.viewport else { return }
                    if let top = visit.topRow, let index = rows.firstIndex(of: top) {
                        // Align the same fractional point of the stack and viewport.
                        let y = (CGFloat(index) + visit.rowFraction) * rowHeight
                        let anchor = UnitPoint(x: 0, y: min(1, y / (metrics.height - metrics.viewport)))
                        proxy.scrollTo(Target.list, anchor: anchor)
                    } else if rows.contains(visit.openedRow) {
                        proxy.scrollTo(visit.openedRow, anchor: .center)
                    }
                }
        } else {
            content
        }
    }
}

private enum DirectoryFileColumns {
    static let allocated = FileColumn("allocated", 72)
    static let share = FileColumn("share", 46)
    static let logical = FileColumn("logical", 65)
    static let files = FileColumn("files", 58)
    static let location = FileColumn("location", FileListLayout.searchLocationWidth)
    static let change = FileColumn("change", 68)
}

private struct DirectoryRowView: View, Equatable {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let result: SearchResult?
    let model: IndexViewModel
    let compact: Bool
    let share: Double
    let delta: Int64
    let isSelected: Bool
    let searchLocation: String?
    let searchHighlight: FileSearchHighlight?
    let widths: FileColumnWidths
    var isRemainder = false
    var showsRapid = false
    var showFiles: ((String) -> Void)? = nil
    var isPreview = false
    var estimate: HistoricalDirectoryPage.Row?
    var historyRoot: String?
    var openHistory: ((String) -> Void)?
    var changeAvailable = false
    var shareAvailable = true

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.result == rhs.result && lhs.model === rhs.model && lhs.compact == rhs.compact && lhs.isPreview == rhs.isPreview
            && lhs.share == rhs.share && lhs.delta == rhs.delta && lhs.isSelected == rhs.isSelected
            && lhs.searchLocation == rhs.searchLocation && lhs.searchHighlight == rhs.searchHighlight
            && lhs.widths == rhs.widths
            && lhs.isRemainder == rhs.isRemainder
            && lhs.showsRapid == rhs.showsRapid && lhs.historyRoot == rhs.historyRoot && lhs.estimate == rhs.estimate && lhs.changeAvailable == rhs.changeAvailable
            && lhs.shareAvailable == rhs.shareAvailable
    }

    private func dedupTooltip(_ result: SearchResult, allocated: String) -> String {
        let unique = language.bytes(result.displayUniqueAllocatedSize)
        let freeable = language.bytes(result.displayFreeableSize)
        return result.metadata.path + "\n" + language.text("按路径 \(allocated) · 去重后 \(unique) · 预计可释放 \(freeable)")
    }

    @ViewBuilder private var rowName: some View {
        if let estimate {
            let root = historyRoot ?? model.currentDirectoryPath
            let prefix = root == "/" ? "/" : root + "/"
            let name = showsRapid && estimate.path.hasPrefix(prefix) ? String(estimate.path.dropFirst(prefix.count)) : PathRules.name(of: estimate.path)
            Text(verbatim: estimate.path == root ? language.text("当前目录 · 直属变化文件") : name)
                .lineLimit(1).truncationMode(.middle)
        } else if let result, showsRapid {
            let base = model.currentDirectoryPath == "/" ? "/" : model.currentDirectoryPath + "/"
            let path = result.id.hasPrefix(base) ? String(result.id.dropFirst(base.count)) : result.id
            Text(verbatim: result.id == model.currentDirectoryPath ? language.text("当前目录 · 直属变化文件") : path)
                .lineLimit(1).truncationMode(.middle)
        } else if let result, searchLocation == nil {
            Text(result.metadata.name).lineLimit(1).truncationMode(.middle)
        } else if let result {
            let hit = searchHighlight
            VStack(alignment: .leading, spacing: zoom.points(1)) {
                highlighted(result.metadata.name, segments: hit?.nameSegments ?? [])
                    .font(zoom.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                if let path = hit?.parentPath, !path.isEmpty {
                    highlighted(path, segments: hit?.parentSegments ?? [])
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private static let lightSearchColors = searchColors([0x005CBD, 0x7C3999, 0xA04900, 0x00746A, 0xA62558, 0x526808])
    private static let darkSearchColors = searchColors([0x75B8FF, 0xD9A6FF, 0xFFB76A, 0x55DAC8, 0xFF91B6, 0xB7D775])

    private static func searchColors(_ rgbValues: [UInt32]) -> [Color] {
        rgbValues.map { rgb in
            Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
        }
    }

    private func highlighted(_ text: String, segments: [FileSearchHighlight.Segment]) -> Text {
        var value = AttributedString(text)
        let dark = colorScheme == .dark
        let colors = dark ? Self.darkSearchColors : Self.lightSearchColors
        for segment in segments {
            let range = segment.range
            guard let match = Range(NSRange(location: range.lowerBound, length: range.count), in: text),
                  let start = AttributedString.Index(match.lowerBound, within: value),
                  let end = AttributedString.Index(match.upperBound, within: value) else { continue }
            let color = colors[segment.termIndex % colors.count]
            value[start..<end].foregroundColor = color
            value[start..<end].backgroundColor = color.opacity(dark ? 0.20 : 0.13)
            value[start..<end].inlinePresentationIntent = .stronglyEmphasized
        }
        return Text(value)
    }

    private func rowHelp(allocated: String, needsReview: Bool) -> String {
        guard let result else {
            guard let estimate else { return "" }
            return estimate.path + "\n" + (estimate.detailsMissing ? language.text("明细缺失") + " · " : "") + allocated
        }
        var lines = [isRemainder ? result.id : dedupTooltip(result, allocated: allocated)]
        if needsReview {
            lines.append(language.text("增长超过当前占用。请核对所选时段的记录是否完整，或等待索引更新。"))
        }
        if isRemainder {
            if result.id == model.currentDirectoryPath {
                lines.append(language.text("仅统计当前目录中仍有索引的直属变化文件。"))
            } else {
                lines.append(language.text("剩余部分已扣除单列的子目录，包括被方向筛选隐藏的子目录。大小和文件数包含其余未变化的文件。"))
            }
        }
        if showsRapid { lines.append(language.text("按住 ⌥ 点按可查看文件列表")) }
        return lines.joined(separator: "\n")
    }

    private func columnWidth(_ column: FileColumn) -> CGFloat {
        zoom.points(widths.width(column.id, fallback: column.width))
    }

    var body: some View {
        let missing = isRemainder && result?.totals == nil && estimate?.estimatedBytes == nil
        let needsReview = showsRapid && result?.rapidGrowthNeedsReview(delta) == true
        let bytes = result?.displayAllocatedSize ?? estimate?.estimatedBytes ?? 0
        let allocated = estimate.map { row in
            row.estimatedBytes.map { language.text("约 \(language.bytes($0))") } ?? language.text("无法估算")
        } ?? (missing ? "—" : language.bytes(bytes))
        let folder = estimate != nil || result?.metadata.kind == .directory
        let row = VStack(spacing: zoom.points(2)) {
            HStack(spacing: zoom.points(FileListLayout.columnSpacing)) {
                HStack(spacing: zoom.points(FileListLayout.columnSpacing)) {
                    Image(systemName: folder ? "folder.fill" : "doc")
                        .foregroundStyle(folder ? .yellow : .secondary)
                        .frame(width: zoom.points(14))
                    rowName.frame(maxWidth: .infinity, alignment: .leading)
                    if estimate?.detailsMissing == true {
                        Text(language.text("明细缺失")).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if isRemainder && (estimate?.path ?? result?.id) != (historyRoot ?? model.currentDirectoryPath) {
                        Text(language.text("剩余部分")).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if needsReview {
                        Label(language.text("待核对"), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(allocated).frame(width: columnWidth(DirectoryFileColumns.allocated), alignment: .trailing)
                if !compact {
                    Text(missing || !shareAvailable || estimate?.estimatedBytes == nil && estimate != nil ? "—" : UIFormat.percent(share))
                        .frame(width: columnWidth(DirectoryFileColumns.share), alignment: .trailing)
                    Text(missing || result == nil ? "—" : language.bytes(result?.displayLogicalSize ?? 0))
                        .frame(width: columnWidth(DirectoryFileColumns.logical), alignment: .trailing)
                    Text(missing || result == nil ? "—" : (result?.displayFileCount ?? 0).formatted())
                        .frame(width: columnWidth(DirectoryFileColumns.files), alignment: .trailing)
                }
                if let searchLocation, let result {
                    Button {
                        model.open(result)
                    } label: {
                        Text(language.text("定位"))
                            .frame(minHeight: zoom.points(20))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PanelLinkStyle())
                    .frame(width: columnWidth(DirectoryFileColumns.location), alignment: .trailing)
                    .accessibilityLabel(language.text("定位 \(searchLocation)"))
                    .accessibilityIdentifier("search-result-locate")
                    .help(language.text("定位 \(searchLocation)"))
                } else {
                    Text(estimate == nil || changeAvailable ? language.signedBytes(delta) : "—")
                        .foregroundStyle(MetricView.changeTint(delta))
                        .frame(width: columnWidth(DirectoryFileColumns.change), alignment: .trailing)
                }
            }
            .font(zoom.caption2)
            .lineLimit(1)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(.quaternary.opacity(0.2))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(.blue.opacity(0.65))
                        .frame(width: geometry.size.width * share)
                    if delta != 0 && !missing && !needsReview {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(delta > 0 ? .orange : .green)
                            .frame(width: geometry.size.width * min(0.2, abs(Double(delta)) / Double(max(1, bytes))))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
            .frame(height: zoom.points(3))
        }
        .padding(.vertical, zoom.points(4))
        if isPreview {
            row
        } else {
            let interactive = row
                .background(Color.accentColor.opacity(isSelected ? 0.19 : hovering ? 0.10 : 0))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .onTapGesture { if startsBrowseClick() { activateRow() } }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            if let result {
                interactive
                    .help(rowHelp(allocated: allocated, needsReview: needsReview))
                    .accessibilityAction { activateRow() }
                    .pathContextMenu(for: result.metadata, model: model, showFiles: showFiles)
            } else if let estimate {
                let name = PathRules.name(of: estimate.path)
                let values = estimate.detailsMissing ? [name, allocated, language.text("明细缺失")] : [name, allocated]
                interactive
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(values.joined(separator: " · ")))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { activateRow() }
                    .accessibilityIdentifier(estimate.path)
                    .help(rowHelp(allocated: allocated, needsReview: needsReview))
            }
        }
    }

    private func activateRow() {
        if let estimate { openHistory?(estimate.path); return }
        guard let result else { return }
        let option = (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.option)
        if let showFiles, option || result.id == model.currentDirectoryPath {
            showFiles(result.id)
        } else {
            model.select(result.metadata)
        }
    }
}

struct FileSpaceDetailView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let record: FileMetadata
    @State private var detail: FileSpaceDetail?
    @State private var error: String?
    @State private var refresh = 0
    @State private var isReading = true

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            Text(record.name).font(zoom.formTitle)
            if let detail {
                Text(language.text("按路径分配 \(language.bytes(Int64(clamping: detail.allocated)))"))
                Text(language.text("文件独占 \(language.bytes(Int64(clamping: detail.privateBytes)))"))
                Text(language.text("删除此路径预计可释放 \(language.bytes(Int64(clamping: detail.freeable)))"))
                if detail.links > 1 { Text(language.text("硬链接数 \(detail.links)")) }
            } else if let error {
                Text(language.text("无法复核：\(error)")).font(zoom.formDetail)
            } else { readingIndicator }
            HStack {
                Button(language.text("重新读取")) {
                    isReading = true
                    refresh += 1
                }
                .disabled(isReading)
                if isReading && (detail != nil || error != nil) { readingIndicator }
            }
            .font(zoom.formDetail)
            .controlSize(zoom.smallControl)
        }
        .padding().frame(minWidth: zoom.points(235), alignment: .leading)
        .task(id: refresh) {
            isReading = true
            let measured = await Task.detached { Result { try FileSpaceDetail.read(record) } }.value
            guard !Task.isCancelled else { return }
            switch measured {
            case .success(let value): detail = value; error = nil
            case .failure(let failure): detail = nil; error = failure.localizedDescription
            }
            isReading = false
        }
    }

    private var readingIndicator: some View {
        ProgressView().controlSize(zoom.smallControl)
            .accessibilityLabel(language.text("正在读取文件空间详情"))
    }
}
