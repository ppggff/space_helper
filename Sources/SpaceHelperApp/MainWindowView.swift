import AppKit
import Combine
import SwiftUI

struct MainWindowView: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    @ObservedObject var updates: AppUpdates
    @Binding var selectedSection: Section
    @State private var confirmsQuit = false
    @State private var searchExpanded = false
    @State private var searchFocusRequest = 0

    enum Section {
        case monitoring
        case settings
    }

    var body: some View {
        Group {
            if selectedSection == .monitoring {
                ContentView(catalog: catalog, openSettings: { selectedSection = .settings },
                            searchExpanded: searchExpanded, searchFocusRequest: searchFocusRequest,
                            expandSearch: { _ = expandSearch() }, dismissSearch: { _ = dismissSearch() })
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text(language.text("设置")).font(.headline)
                        Spacer()
                        Button(language.text("退出 Space Helper")) { confirmsQuit = true }
                            .help(language.text("保存数据并结束所有后台监控"))
                            .accessibilityIdentifier("quit-space-helper")
                        Button(language.text("返回")) { selectedSection = .monitoring }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    SettingsView(catalog: catalog, updates: updates)
                }
                .alert(language.text("退出 Space Helper？"), isPresented: $confirmsQuit) {
                    Button(language.text("取消"), role: .cancel) {}
                        .keyboardShortcut(.defaultAction)
                    Button(language.text("退出"), role: .destructive) { NSApp.terminate(nil) }
                } message: {
                    Text(language.text("保存数据并结束所有后台监控"))
                }
            }
        }
        .frame(minWidth: 740, minHeight: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(catalog.isTerminating)
        .background(MainWindowConfiguration(
            goToParent: selectedSection == .monitoring ? { catalog.selectedModel.goToParent() } : nil,
            expandSearch: selectedSection == .monitoring ? expandSearch : nil,
            dismissSearch: selectedSection == .monitoring ? dismissSearch : nil,
            updateBadge: updateBadge
        ))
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

    private func expandSearch() -> Bool {
        guard catalog.selectedModel.isMonitoring else { return false }
        searchExpanded = true
        searchFocusRequest &+= 1
        return true
    }

    private func dismissSearch() -> Bool {
        let model = catalog.selectedModel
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
    var updateBadge: UpdateBadge?

    func makeNSView(context: Context) -> WindowAttachment { WindowAttachment() }

    func updateNSView(_ view: WindowAttachment, context: Context) {
        view.goToParent = goToParent
        view.expandSearch = expandSearch
        view.dismissSearch = dismissSearch
        view.updateBadge = updateBadge
    }

    static func dismantleNSView(_ view: WindowAttachment, coordinator: ()) {
        view.removeBadge()
    }

    final class WindowAttachment: NSView {
        var goToParent: (() -> Void)?
        var expandSearch: (() -> Bool)?
        var dismissSearch: (() -> Bool)?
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
            window.initialFirstResponder = self
            navigationKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handleKey(event) == true ? nil : event
            }
        }

        private func handleKey(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let editor = window.firstResponder as? NSTextView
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
