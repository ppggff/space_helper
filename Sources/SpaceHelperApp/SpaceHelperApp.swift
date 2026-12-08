import AppKit
import Combine
import Sparkle
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updater = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") == nil ? nil :
        SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    private var statusItemController: StatusItemController?
    private var appearanceSubscription: AnyCancellable?
    private var terminationPanel: NSPanel?
    private var pendingTerminationWork: [@Sendable () async throws -> Void] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        appearanceSubscription = AppEntry.catalog.$appearance.removeDuplicates().sink { appearance in
            NSApp.appearance = appearance.nativeAppearance
        }
    }

    func configure(catalog: MonitoringCatalog, openWindow: @escaping () -> Void) {
        guard statusItemController == nil else { return }
        statusItemController = StatusItemController(catalog: catalog, openWindow: openWindow)
        if !catalog.showWindowAtLaunch {
            Task { @MainActor in
                NSApp.windows.first(where: { $0.identifier?.rawValue == "main" })?.close()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            statusItemController?.openMainWindow()
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard terminationPanel == nil else { return .terminateLater }
        let language = AppEntry.catalog.interfaceLanguage
        pendingTerminationWork = AppEntry.catalog.beginTermination()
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

    var body: some Scene {
        Window("Space Helper", id: "main") {
            MainWindowView(catalog: catalog, selectedSection: $selectedSection)
            .environment(\.interfaceLanguage, catalog.interfaceLanguage)
            .environment(\.locale, catalog.interfaceLanguage.locale)
            .onAppear {
                appDelegate.configure(catalog: catalog) {
                    openWindow(id: "main")
                }
            }
        }
        .defaultSize(width: 980, height: 690)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                if let updater = appDelegate.updater {
                    CheckForUpdatesCommand(updater: updater.updater, language: catalog.interfaceLanguage)
                }
            }
            CommandGroup(after: .sidebar) {
                Button(catalog.interfaceLanguage.text("上一级目录")) { catalog.selectedModel.goToParent() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(catalog.windowSection != .monitoring)
            }
        }
    }
}

private struct CheckForUpdatesCommand: View {
    let updater: SPUUpdater
    let language: InterfaceLanguage
    @State private var canCheckForUpdates = false

    var body: some View {
        Button(language.text("检查更新…"), action: updater.checkForUpdates)
            .disabled(!canCheckForUpdates)
            .onReceive(updater.publisher(for: \.canCheckForUpdates)) { canCheckForUpdates = $0 }
    }
}
