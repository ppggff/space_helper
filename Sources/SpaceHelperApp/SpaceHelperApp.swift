import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updates = AppUpdates()
    private var statusItemController: StatusItemController?
    private var iconSubscription: AnyCancellable?
    private var appearanceSubscription: AnyCancellable?
    private var aboutPanel: NSPanel?
    private var terminationPanel: NSPanel?
    private var pendingTerminationWork: [@Sendable () async throws -> Void] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        iconSubscription = AppEntry.catalog.$appIcon.removeDuplicates().sink { icon in
            NSApp.applicationIconImage = icon.image
        }
        appearanceSubscription = AppEntry.catalog.$appearance.removeDuplicates().sink { appearance in
            NSApp.appearance = appearance.nativeAppearance
        }
    }

    func configure(catalog: MonitoringCatalog, openWindow: @escaping () -> Void, showMonitoring: @escaping () -> Void,
                   showSettings: @escaping () -> Void, addLocation: @escaping () -> Void) {
        guard statusItemController == nil else { return }
        statusItemController = StatusItemController(catalog: catalog, openWindow: openWindow, showMonitoring: showMonitoring,
                                                     showSettings: showSettings, addLocation: addLocation)
        if !catalog.showWindowAtLaunch, !catalog.locations.isEmpty {
            Task { @MainActor in
                NSApp.windows.first(where: { $0.identifier?.rawValue == "main" })?.close()
            }
        }
    }

    func showAbout() {
        if aboutPanel == nil {
            let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                                backing: .buffered, defer: false)
            panel.title = "Space Helper"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            let content = NSHostingController(rootView: AboutView(catalog: AppEntry.catalog))
            panel.contentViewController = content
            panel.setContentSize(content.view.fittingSize)
            panel.center()
            aboutPanel = panel
        }
        aboutPanel?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let statusItemController else { return true }
        // A panel such as the updater can be visible while the main window is closed.
        let main = sender.windows.first { $0.identifier?.rawValue == "main" }
        if main?.isMiniaturized == true {
            statusItemController.openMainWindow()
        } else if main?.isVisible != true {
            statusItemController.openMonitoring()
        } else {
            return true
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationPanel == nil else { return .terminateLater }
        let language = AppEntry.catalog.interfaceLanguage
        pendingTerminationWork = AppEntry.catalog.beginTermination()
        if DailyConnection.connected && (updates.installingUpdate || !UserDefaults.standard.bool(forKey: DailyConnection.preference)) {
            let directory = AppEntry.settingsURL.deletingLastPathComponent()
            pendingTerminationWork.append {
                try await DailyConnection.stopAgent(directory: directory)
            }
        }
        if updates.installingUpdate && DailyConnection.restrictedAvailable {
            pendingTerminationWork.append { try await DailyConnection.unregisterDaemon() }
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 328, height: 72),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Space Helper"
        panel.hidesOnDeactivate = false
        let indicator = NSProgressIndicator(frame: .zero)
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isIndeterminate = true
        indicator.startAnimation(nil)
        let label = NSTextField(labelWithString: language.text("正在保存并退出…"))
        let content = NSStackView(views: [indicator, label])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        if let view = panel.contentView {
            view.addSubview(content)
            NSLayoutConstraint.activate([
                content.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                content.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                indicator.widthAnchor.constraint(equalToConstant: 18),
                indicator.heightAnchor.constraint(equalToConstant: 18)
            ])
        }
        terminationPanel = panel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        saveAndQuit(sender)
        return .terminateLater
    }

    private func saveAndQuit(_ app: NSApplication) {
        let work = pendingTerminationWork
        Task.detached(priority: .userInitiated) { [self] in
            for (index, save) in work.enumerated() {
                do {
                    try await save()
                } catch {
                    let message = error.localizedDescription
                    RunLoop.main.perform(inModes: [.default, .modalPanel]) {
                        MainActor.assumeIsolated {
                            self.pendingTerminationWork.removeFirst(index)
                            self.retryTermination(app, message: message)
                        }
                    }
                    return
                }
            }
            // While AppKit is waiting for a termination reply it runs the
            // modal loop, which does not drive the usual MainActor queue.
            RunLoop.main.perform(inModes: [.default, .modalPanel]) {
                MainActor.assumeIsolated { app.reply(toApplicationShouldTerminate: true) }
            }
        }
    }

    private func retryTermination(_ app: NSApplication, message: String) {
        guard let terminationPanel else { return }
        let language = AppEntry.catalog.interfaceLanguage
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = language.text("退出前保存失败")
        alert.informativeText = message
        alert.addButton(withTitle: language.text("重试保存"))
        alert.beginSheetModal(for: terminationPanel) { [weak self] _ in self?.saveAndQuit(app) }
    }
}

struct SpaceHelperApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @ObservedObject private var catalog = AppEntry.catalog
    @Environment(\.openWindow) private var openWindow
    @State private var selectedSection = MainWindowView.Section.monitoring
    @State private var showsAddLocation = false

    var body: some Scene {
        Window("Space Helper", id: "main") {
            MainWindowView(catalog: catalog, updates: appDelegate.updates,
                           selectedSection: $selectedSection, showsAddLocation: $showsAddLocation)
            .environment(\.interfaceLanguage, catalog.interfaceLanguage)
            .environment(\.locale, catalog.interfaceLanguage.locale)
            .environment(\.interfaceScale, catalog.interfaceScale)
            .onAppear {
                appDelegate.configure(catalog: catalog, openWindow: { openWindow(id: "main") }, showMonitoring: {
                    selectedSection = .monitoring
                }, showSettings: {
                    selectedSection = .settings
                }, addLocation: {
                    selectedSection = .monitoring
                    showsAddLocation = true
                })
            }
        }
        .defaultSize(width: 980, height: 690)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(catalog.interfaceLanguage.text("关于 Space Helper"), action: appDelegate.showAbout)

                if appDelegate.updates.isConfigured {
                    CheckForUpdatesCommand(updates: appDelegate.updates, language: catalog.interfaceLanguage)
                }
            }
            CommandGroup(after: .sidebar) {
                Button(catalog.interfaceLanguage.text("上一级目录")) { catalog.currentModel?.goToParent() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(catalog.windowSection != .monitoring || catalog.currentModel == nil)
                Divider()
                Button(catalog.interfaceLanguage.text("放大")) { catalog.interfaceScale = catalog.interfaceScale.stepped(by: 1) }
                    .keyboardShortcut("+", modifiers: .command)
                    .disabled(catalog.interfaceScale == .largest)
                Button(catalog.interfaceLanguage.text("缩小界面")) { catalog.interfaceScale = catalog.interfaceScale.stepped(by: -1) }
                    .keyboardShortcut("-", modifiers: .command)
                    .disabled(catalog.interfaceScale == .smaller)
                Button(catalog.interfaceLanguage.text("实际大小")) { catalog.interfaceScale = .actual }
                    .keyboardShortcut("0", modifiers: .command)
                    .disabled(catalog.interfaceScale == .actual)
            }
            CommandGroup(replacing: .appSettings) {
                Button(catalog.interfaceLanguage.text("设置…")) {
                    selectedSection = .settings
                    openWindow(id: "main")
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

private struct CheckForUpdatesCommand: View {
    @ObservedObject var updates: AppUpdates
    let language: InterfaceLanguage

    var body: some View {
        Button(language.text("检查更新…"), action: updates.checkForUpdates)
            .disabled(!updates.canCheckForUpdates)
    }
}
