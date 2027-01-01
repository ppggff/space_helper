import SwiftUI
import SpaceHelperCore

struct MonitoringToolbarLayout {
    static let minimumWindowWidth: CGFloat = 740
    static let searchTitleLimit: CGFloat = 160
    let locationWidth: CGFloat
    let searchWidth: CGFloat

    init(showsUpdate: Bool, showsWarning: Bool) {
        // AppKit decides overflow before SwiftUI receives the new window size.
        // Size both items for the narrowest window and let the native drag space grow.
        let windowControlsAndInsets: CGFloat = 100
        let dragSpace: CGFloat = 56
        let buttonSlot: CGFloat = 28 + 4
        let actions = 2 + (showsUpdate ? 1 : 0) + (showsWarning ? 1 : 0)
        let available = Self.minimumWindowWidth - windowControlsAndInsets - dragSpace - CGFloat(actions) * buttonSlot
        locationWidth = available - buttonSlot
        searchWidth = available - Self.searchTitleLimit
    }
}

struct MonitoringLocationTitle: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let model: IndexViewModel
    let searchExpanded: Bool

    var body: some View {
        let searching = model.canBrowseIndex && (searchExpanded || !model.query.isEmpty)
        HStack(spacing: 8) {
            monitoringLocation
                .frame(maxWidth: searching ? MonitoringToolbarLayout.searchTitleLimit : 240, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                .help(model.rootPath)
            if !searching { monitoringAddress }
        }
    }

    private var monitoringAddress: some View {
        Text(verbatim: model.rootPath)
            .font(zoom.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            .help(model.rootPath)
            .pathContextMenu(model.rootPath, detail: catalog.selectedLocation.isDisk ? nil : .folder(model))
    }

    @ViewBuilder private var monitoringLocation: some View {
        let folders = catalog.enabledFileLocations
        let title = catalog.selectedLocation.displayName(in: language)
        if folders.count > 1 {
            Menu {
                ForEach(folders) { folder in
                    Button { catalog.select(folder.id) } label: {
                        if folder.id == catalog.selectedID {
                            Label(folder.displayName(in: language), systemImage: "checkmark")
                        } else {
                            Text(folder.displayName(in: language))
                        }
                    }
                }
            } label: {
                Text(title).font(zoom.headline).truncationMode(.middle)
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel(language.text("监控位置"))
            .accessibilityValue(title)
            .accessibilityIdentifier("monitoring-location")
            .pathContextMenu(model.rootPath, detail: .folder(model))
        } else {
            Text(title).font(zoom.headline).truncationMode(.middle).lineLimit(1)
                .pathContextMenu(model.rootPath, detail: catalog.selectedLocation.isDisk ? nil : .folder(model))
        }
    }
}

struct MonitoringTitleActions: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let model: IndexViewModel
    let searchWidth: CGFloat
    let addCustomLocation: () -> Void
    let searchExpanded: Bool
    let searchFocusRequest: Int
    let expandSearch: () -> Void
    let dismissSearch: () -> Void
    @State private var needsDiskAccess = false
    @State private var scopeButton = SearchScopeButtonAnchor()

    var body: some View {
        HStack(spacing: 4) {
            if showsSearch {
                searchBar.frame(width: searchWidth)
            } else if !catalog.selectedLocation.isDisk {
                TitleBarButton(symbol: "magnifyingglass", title: language.text("搜索"),
                               help: language.text(model.canBrowseIndex ? "搜索 · ⌘F 或 /" : "监控未启动，暂时不能搜索"),
                               action: expandSearch)
                    .disabled(!model.canBrowseIndex)
                    .accessibilityIdentifier("show-search")
            }
            monitoringButton.fixedSize()
            if !catalog.hasCustomLocations {
                TitleBarButton(symbol: "folder.badge.plus", title: language.text("添加自定义位置…"),
                               help: language.text("选择一个文件夹，查看文件占用和变化。"), action: addCustomLocation)
                    .accessibilityIdentifier("add-first-monitoring-location")
            }
        }
        .alert(language.text("需要完全磁盘访问"), isPresented: $needsDiskAccess) {
            Button(language.text("打开系统设置"), action: DiskAccessSettings.openFullDiskAccess)
            Button(language.text("重新验证"), action: startFolders)
            Button(language.text("取消"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text(language.text("启用 Space Helper 的完全磁盘访问后，返回这里重新验证。"))
        }
    }

    private var showsSearch: Bool { model.canBrowseIndex && (searchExpanded || !model.query.isEmpty) }

    @ViewBuilder private var monitoringButton: some View {
        if catalog.stoppingFiles && !catalog.fileMonitoringRequested {
            ProgressView().controlSize(.small)
                .frame(width: 28, height: 28)
                .accessibilityLabel(language.text("正在停止…"))
                .toolbarHelp(language.text("正在停止…"))
        } else if catalog.fileMonitoringRequested {
            if let warning = catalog.accessWarning {
                TitleBarButton(symbol: "exclamationmark.triangle", title: language.text("重新验证"),
                               help: language.text(warning), rise: 1) {
                    Task { if await !catalog.verifyDiskAccess().isGranted { needsDiskAccess = true } }
                }
                    .foregroundStyle(.orange)
            }
            TitleBarButton(symbol: "stop.fill", title: language.text("停止"),
                           help: language.text("停止监控所有文件夹"), action: catalog.stopFolderMonitoring)
                .accessibilityIdentifier("stop-all-folders")
        } else {
            TitleBarButton(symbol: "play.fill", title: language.text("开始"),
                           help: language.text("开始监控文件夹"), action: startFolders)
                .disabled(catalog.enabledFileLocations.isEmpty)
                .accessibilityIdentifier("start-all-folders")
        }
    }

    private func startFolders() {
        Task {
            // Monitoring also does not start when every location was disabled during the check.
            if await !catalog.startFolderMonitoring(), !catalog.diskAccessStatus.isGranted { needsDiskAccess = true }
        }
    }

    private var searchBar: some View {
        HStack(spacing: zoom.points(2)) {
            Group {
                if model.isLoading {
                    ProgressView().controlSize(zoom.miniControl)
                        .accessibilityLabel(language.text("正在读取索引"))
                } else {
                    Image(systemName: "magnifyingglass")
                        .font(zoom.caption).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: zoom.points(16))
            WindowSearchField(text: Binding(get: { model.query }, set: { model.query = $0 }),
                              enabled: model.canBrowseIndex, focusRequest: searchFocusRequest,
                              submit: model.refresh, remember: catalog.rememberSearch)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
            if !model.query.isEmpty {
                Button {
                    model.query = ""
                    expandSearch()
                } label: {
                    searchIcon("xmark.circle.fill")
                }
                .buttonStyle(BrowseButtonStyle(tint: .primary))
                .accessibilityLabel(language.text("清空搜索"))
                .accessibilityIdentifier("clear-search")
                .toolbarHelp(language.text("清空搜索"))
            }
            searchHistoryMenu
            searchScopeMenu
            Button {
                model.fuzzySearch.toggle()
            } label: {
                searchIcon("asterisk")
            }
            .buttonStyle(BrowseButtonStyle(selected: model.fuzzySearch, tint: .primary))
            .accessibilityLabel(language.text("模糊匹配"))
            .accessibilityAddTraits(model.fuzzySearch ? .isSelected : [])
            .accessibilityIdentifier("fuzzy-search")
            .toolbarHelp(language.text("模糊匹配：字符按顺序出现即可。词前加 = 要求连续匹配，例如 =config bak。"))
            Button(action: dismissSearch) { searchIcon("chevron.up") }
                .buttonStyle(BrowseButtonStyle(tint: .primary))
                .accessibilityLabel(language.text("收起搜索"))
                .accessibilityIdentifier("hide-search")
                .toolbarHelp(language.text("收起搜索 · Esc"))
        }
        .padding(.horizontal, zoom.points(8))
        .frame(height: 28)
        .dashboardCard()
    }

    private var searchHistoryMenu: some View {
        let title = language.text("搜索历史")
        return Menu {
            if catalog.searchHistory.isEmpty {
                Text(language.text("暂无搜索历史"))
            } else {
                ForEach(catalog.searchHistory, id: \.self) { query in
                    Button {
                        catalog.rememberSearch(query)
                        model.query = query
                    } label: {
                        Text(verbatim: query)
                    }
                }
                Divider()
                Button(language.text("清空搜索历史"), action: catalog.clearSearchHistory)
            }
        } label: {
            searchIcon("clock.arrow.circlepath")
        }
        .modifier(SearchMenuAppearance())
        .accessibilityLabel(title)
        .accessibilityIdentifier("search-history")
        .toolbarHelp(title)
    }

    private var searchScopeMenu: some View {
        let scopeName = language.text(model.searchScope.label)
        let scoped = model.searchScope == .directory
        return Button {
            scopeButton.show(for: model, language: language)
        } label: {
            searchIcon(scoped ? "folder.fill" : "folder")
        }
        .buttonStyle(BrowseButtonStyle(selected: scoped, tint: scoped ? .accentColor : .primary))
        .accessibilityAddTraits(scoped ? .isSelected : [])
        .background(SearchScopeButtonAnchor.Position(anchor: scopeButton).allowsHitTesting(false))
        .accessibilityLabel(language.text("搜索范围"))
        .accessibilityValue(scopeName)
        .accessibilityIdentifier("search-scope")
        .toolbarHelp(language.text("搜索范围：\(scopeName)"))
    }

    private func searchIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).modifier(SearchIconAppearance())
    }
}

private struct SearchIconAppearance: ViewModifier {
    @Environment(\.interfaceScale) private var zoom
    static func size(for zoom: InterfaceScale) -> CGSize {
        CGSize(width: min(28, zoom.points(23)), height: min(26, zoom.points(22)))
    }

    func body(content: Content) -> some View {
        let size = Self.size(for: zoom)
        content.font(zoom.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .opacity(0.75)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
    }
}

private struct SearchMenuAppearance: ViewModifier {
    @Environment(\.interfaceScale) private var zoom
    @State private var hovering = false

    func body(content: Content) -> some View {
        let size = SearchIconAppearance.size(for: zoom)
        content
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .controlSize(zoom.smallControl)
            .fixedSize()
            .opacity(hovering ? 0.85 : 0.58)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .background(Color.primary.opacity(hovering ? 0.09 : 0),
                        in: RoundedRectangle(cornerRadius: 5))
            .onHover { hovering = $0 }
    }
}
