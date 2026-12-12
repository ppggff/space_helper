import AppKit
import Combine
import SwiftUI

struct MainWindowView: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    @ObservedObject var updates: AppUpdates
    @Binding var selectedSection: Section
    @Binding var showsAddLocation: Bool
    @State private var searchExpanded = false
    @State private var searchFocusRequest = 0

    enum Section {
        case monitoring
        case settings
    }

    var body: some View {
        ScaledWindowContent(scale: catalog.interfaceScale) {
            if selectedSection == .monitoring {
                if let model = catalog.currentModel {
                    ContentView(catalog: catalog, model: model, openSettings: { selectedSection = .settings },
                                addCustomLocation: { showsAddLocation = true },
                                searchExpanded: searchExpanded, searchFocusRequest: searchFocusRequest,
                                expandSearch: { _ = expandSearch() }, dismissSearch: { _ = dismissSearch() })
                } else {
                    emptyMonitoring
                }
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: zoom.points(6)) {
                        Text(language.text("设置")).font(zoom.headline)
                        Spacer()
                        Button(language.text("返回")) { selectedSection = .monitoring }
                    }
                    .padding(.horizontal, zoom.points(10))
                    .padding(.top, zoom.points(10))
                    SettingsView(catalog: catalog, updates: updates)
                }
            }
        }
        .frame(minWidth: 740, minHeight: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // AppKit can hide its separator at the scroll edge. Keep one physical pixel outside the zoomed content.
        .overlay(alignment: .top) {
            Color(nsColor: .separatorColor)
                .frame(height: 1 / displayScale)
                .allowsHitTesting(false)
        }
        .disabled(catalog.isTerminating)
        .background(MainWindowConfiguration(
            goToParent: selectedSection == .monitoring ? { catalog.currentModel?.goToParent() } : nil,
            expandSearch: selectedSection == .monitoring ? expandSearch : nil,
            dismissSearch: selectedSection == .monitoring ? dismissSearch : nil,
            zoomIn: { catalog.interfaceScale = catalog.interfaceScale.stepped(by: 1) },
            updateBadge: updateBadge
        ))
        .sheet(isPresented: $showsAddLocation) {
            AddMonitoringLocationView(catalog: catalog, selectAfterAdding: true)
                .scaleAppSheet()
                .environment(\.interfaceLanguage, language)
        }
        .onAppear { catalog.setWindowSection(selectedSection) }
        .onDisappear { catalog.setWindowSection(nil) }
        .onChange(of: selectedSection) { _, section in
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

    private var emptyMonitoring: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button(language.text("设置")) { selectedSection = .settings }
            }
            .padding(zoom.points(10))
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

    private var updateBadge: UpdateBadge? {
        guard selectedSection == .monitoring, let version = updates.availableVersion else { return nil }
        return UpdateBadge(
            title: language.text("有可用更新"),
            detail: language.text("版本 \(version) 可用，点击检查更新"),
            enabled: updates.canCheckForUpdates && !catalog.isTerminating,
            action: updates.checkForUpdates
        )
    }
}

private struct UpdateBadge: View {
    let title: String
    let detail: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "arrow.down.circle")
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 7)
                .frame(height: 18)
                .foregroundStyle(Color.accentColor)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .help(detail)
        .accessibilityIdentifier("available-app-update")
        .disabled(!enabled)
        .fixedSize()
        .padding(.trailing, 8)
    }
}

private struct MainWindowConfiguration: NSViewRepresentable {
    var goToParent: (() -> Void)?
    var expandSearch: (() -> Bool)?
    var dismissSearch: (() -> Bool)?
    var zoomIn: (() -> Void)?
    var updateBadge: UpdateBadge?

    func makeNSView(context: Context) -> WindowAttachment { WindowAttachment() }

    func updateNSView(_ view: WindowAttachment, context: Context) {
        view.goToParent = goToParent
        view.expandSearch = expandSearch
        view.dismissSearch = dismissSearch
        view.zoomIn = zoomIn
        view.updateBadge = updateBadge
    }

    static func dismantleNSView(_ view: WindowAttachment, coordinator: ()) {
        view.removeBadge()
    }

    final class WindowAttachment: NSView {
        var goToParent: (() -> Void)?
        var expandSearch: (() -> Bool)?
        var dismissSearch: (() -> Bool)?
        var zoomIn: (() -> Void)?
        var updateBadge: UpdateBadge? { didSet { refreshBadge() } }

        private var navigationKeys: Any?
        private var badgeAccessory: NSTitlebarAccessoryViewController?
        private weak var badgeWindow: NSWindow?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refreshBadge()
            if let navigationKeys { NSEvent.removeMonitor(navigationKeys) }
            guard let window else { navigationKeys = nil; return }
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.titlebarSeparatorStyle = .none
            window.initialFirstResponder = self
            navigationKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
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

        private func refreshBadge() {
            if badgeWindow !== window { removeBadge() }
            guard let window, let updateBadge else {
                removeBadge()
                return
            }
            if let host = badgeAccessory?.view as? NSHostingView<UpdateBadge> {
                let current = host.rootView
                guard current.title != updateBadge.title || current.detail != updateBadge.detail ||
                    current.enabled != updateBadge.enabled else { return }
                host.rootView = updateBadge
                host.setFrameSize(host.fittingSize)
                return
            }
            let host = NSHostingView(rootView: updateBadge)
            host.setFrameSize(host.fittingSize)
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .right
            accessory.view = host
            window.addTitlebarAccessoryViewController(accessory)
            badgeAccessory = accessory
            badgeWindow = window
        }

        func removeBadge() {
            if let badgeWindow, let badgeAccessory,
                let index = badgeWindow.titlebarAccessoryViewControllers.firstIndex(where: { $0 === badgeAccessory }) {
                badgeWindow.removeTitlebarAccessoryViewController(at: index)
            }
            badgeAccessory = nil
            badgeWindow = nil
        }

        deinit { if let navigationKeys { NSEvent.removeMonitor(navigationKeys) } }
    }
}
