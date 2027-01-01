import AppKit
import Combine
import SwiftUI
import ServiceManagement

struct MainWindowView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    @ObservedObject var updates: AppUpdates
    @Binding var selectedSection: Section
    @Binding var showsAddLocation: Bool
    @State private var settingsTarget: MonitoringSettingsTarget?
    @State private var searchExpanded = false
    @State private var searchFocusRequest = 0

    typealias Section = CatalogSection

    var body: some View {
        let layout = MonitoringToolbarLayout(
            showsUpdate: updates.availableVersion != nil,
            showsWarning: catalog.fileMonitoringRequested && catalog.accessWarning != nil
        )
        return ScaledWindowContent(scale: catalog.interfaceScale) {
            if selectedSection == .settings {
                SettingsView(catalog: catalog, updates: updates, target: settingsTarget)
            } else if let model = catalog.currentModel {
                ContentView(catalog: catalog, model: model) { target in
                    settingsTarget = target
                    selectedSection = .settings
                }
            } else {
                emptyMonitoring
            }
        }
        .safeAreaInset(edge: .top) {
            if let issue = catalog.connectionProblem {
                HStack {
                    Label(language.text("后台连接中断，正在重试"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).help(issue)
                    Spacer()
                    Button(language.text("立即重连")) { catalog.retryRemoteSampling() }
                    Button(language.text("后台监控设置")) { selectedSection = .settings }
                }
                .padding(.horizontal).padding(.vertical, 6).background(.bar)
            } else if catalog.restrictedApprovalNeeded {
                HStack {
                    Text(language.text("请在「登录项与扩展」中允许「Space Helper」，批准后将自动恢复受限目录统计。"))
                    Spacer()
                    Button(language.text("打开登录项与扩展")) { SMAppService.openSystemSettingsLoginItems() }
                }.padding(8).background(.bar)
            } else if let error = catalog.restrictedRegistrationError {
                HStack {
                    Text(language.text("受限目录统计未能恢复")).help(error)
                    Spacer()
                    Button(language.text("重试")) { catalog.restoreRestrictedMonitoring() }
                }.padding(8).background(.bar)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                locationTitle(width: layout.locationWidth)
                    .disabled(catalog.isTerminating)
            }
            .withoutGroupBackground()

            // A native flexible space leaves the drag surface to AppKit.
            ToolbarItem(placement: .principal) { Spacer() }
                .withoutGroupBackground()

            ToolbarItem(placement: .primaryAction) {
                actions(searchWidth: layout.searchWidth)
            }
            .withoutGroupBackground()
        }
        .frame(minWidth: MonitoringToolbarLayout.minimumWindowWidth, minHeight: 560)
        .disabled(catalog.isTerminating)
        .background(MainWindowConfiguration(
            goToParent: selectedSection == .monitoring ? { catalog.currentModel?.goToParent() } : nil,
            expandSearch: selectedSection == .monitoring ? expandSearch : nil,
            dismissSearch: selectedSection == .monitoring ? dismissSearch : nil,
            zoomIn: { catalog.interfaceScale = catalog.interfaceScale.stepped(by: 1) }
        ))
        .sheet(isPresented: $showsAddLocation) {
            AddMonitoringLocationView(catalog: catalog, selectAfterAdding: true)
                .scaleAppSheet()
                .environment(\.interfaceLanguage, language)
        }
        .onAppear { catalog.setWindowSection(selectedSection) }
        .onDisappear { catalog.setWindowSection(nil) }
        .onChange(of: selectedSection) { _, section in
            if section == .monitoring { settingsTarget = nil }
            if catalog.windowSection != nil { catalog.setWindowSection(section) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification))) { note in
            if (note.object as? NSWindow)?.identifier?.rawValue == "main" { catalog.setWindowSection(nil) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification))) { note in
            if (note.object as? NSWindow)?.identifier?.rawValue == "main" { catalog.setWindowSection(selectedSection) }
        }
    }

    @ViewBuilder private func locationTitle(width: CGFloat) -> some View {
        if selectedSection == .settings {
            Text(language.text("设置")).font(zoom.headline)
        } else if let model = catalog.currentModel {
            MonitoringLocationTitle(catalog: catalog, model: model, searchExpanded: searchExpanded)
                .frame(maxWidth: width, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            Text("Space Helper").font(zoom.headline)
        }
    }

    private func actions(searchWidth: CGFloat) -> some View {
        HStack(spacing: 4) {
            if selectedSection == .settings {
                TitleBarButton(symbol: "chevron.left", title: language.text("返回")) {
                    selectedSection = .monitoring
                }
                .accessibilityIdentifier("back-to-monitoring")
            } else {
                if let model = catalog.currentModel {
                    MonitoringTitleActions(
                        catalog: catalog, model: model, searchWidth: searchWidth,
                        addCustomLocation: { showsAddLocation = true },
                        searchExpanded: searchExpanded, searchFocusRequest: searchFocusRequest,
                        expandSearch: { _ = expandSearch() }, dismissSearch: { _ = dismissSearch() }
                    )
                }
                if let version = updates.availableVersion {
                    TitleBarButton(symbol: "arrow.down.circle", title: language.text("有可用更新"),
                                   help: language.text("版本 \(version) 可用，点击检查更新"),
                                   action: updates.checkForUpdates)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityIdentifier("available-app-update")
                        .disabled(!updates.canCheckForUpdates)
                }
                TitleBarButton(symbol: "gearshape", title: language.text("设置")) {
                    selectedSection = .settings
                }
                .accessibilityIdentifier("open-settings")
            }
        }
        .font(zoom.body)
        .controlSize(zoom.regularControl)
        .padding(.trailing, 6)
        .accessibilityElement(children: .contain)
        .disabled(catalog.isTerminating)
    }

    private var emptyMonitoring: some View {
        VStack(spacing: 0) {
            Spacer()
            VStack(spacing: zoom.points(10)) {
                Text(language.text("添加第一个监控位置")).font(zoom.title2.weight(.semibold))
                Text(language.text("选择一个文件夹，查看文件占用和变化。"))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(language.text("添加自定义位置…")) { showsAddLocation = true }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("add-first-monitoring-location")
            }
            .frame(maxWidth: zoom.points(430))
            .padding()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func expandSearch() -> Bool {
        guard catalog.currentModel?.canBrowseIndex == true else { return false }
        searchExpanded = true
        searchFocusRequest &+= 1
        return true
    }

    private func dismissSearch() -> Bool {
        guard let model = catalog.currentModel else { return false }
        guard searchExpanded || !model.query.isEmpty else { return false }
        searchExpanded = false
        model.query = ""
        return true
    }
}

private extension ToolbarContent {
    @ToolbarContentBuilder func withoutGroupBackground() -> some ToolbarContent {
        if #available(macOS 26, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

struct TitleBarButton: View {
    let symbol: String
    let title: String
    var help: String? = nil
    var rise: CGFloat = 0
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .opacity(!enabled ? 0.25 : hovering ? 1 : 0.65)
                .offset(y: -rise)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(BrowseButtonStyle(tint: .primary))
        .onHover { hovering = $0 }
        .toolbarHelp(help ?? title)
    }
}

/// SwiftUI applies the first `help` inside a toolbar item to the whole item,
/// so buttons that share an item need their own native tooltip.
private struct ToolbarTooltip: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { view.toolTip = text }
}

extension View {
    func toolbarHelp(_ text: String) -> some View {
        background(ToolbarTooltip(text: text).accessibilityHidden(true)).accessibilityHint(text)
    }
}

private struct MainWindowConfiguration: NSViewRepresentable {
    var goToParent: (() -> Void)?
    var expandSearch: (() -> Bool)?
    var dismissSearch: (() -> Bool)?
    var zoomIn: (() -> Void)?

    func makeNSView(context: Context) -> WindowAttachment { WindowAttachment() }

    func updateNSView(_ view: WindowAttachment, context: Context) {
        view.goToParent = goToParent
        view.expandSearch = expandSearch
        view.dismissSearch = dismissSearch
        view.zoomIn = zoomIn
    }

    final class WindowAttachment: NSView {
        var goToParent: (() -> Void)?
        var expandSearch: (() -> Bool)?
        var dismissSearch: (() -> Bool)?
        var zoomIn: (() -> Void)?

        private var eventMonitor: Any?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            guard let window else { eventMonitor = nil; return }
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.titlebarSeparatorStyle = .none
            window.initialFirstResponder = self
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handleKey(event) == true ? nil : event
            }
        }

        private func handleKey(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let editor = window.firstResponder as? NSTextView
            if modifiers == .command, event.charactersIgnoringModifiers == "=", let zoomIn {
                zoomIn()
                return true
            }
            if modifiers == .command, event.specialKey == .upArrow, let goToParent {
                goToParent()
                return true
            }
            if modifiers.isEmpty, event.keyCode == 53, editor?.hasMarkedText() != true {
                return dismissSearch?() == true
            }
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
                return expandSearch?() == true
            }
            // A slash typed into an active field is part of its text, including search paths.
            if editor == nil, modifiers.subtracting(.shift).isEmpty, event.characters == "/" {
                return expandSearch?() == true
            }
            return false
        }

        deinit { if let eventMonitor { NSEvent.removeMonitor(eventMonitor) } }
    }
}
