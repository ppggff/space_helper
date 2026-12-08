import AppKit
import Combine
import SwiftUI

struct MainWindowView: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    @ObservedObject var updates: AppUpdates
    @Binding var selectedSection: Section

    enum Section {
        case monitoring
        case settings
    }

    var body: some View {
        Group {
            if selectedSection == .monitoring {
                ContentView(catalog: catalog, openSettings: { selectedSection = .settings })
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text(language.text("设置")).font(.headline)
                        Spacer()
                        Button(language.text("退出 Space Helper")) { NSApp.terminate(nil) }
                            .help(language.text("保存数据并结束所有后台监控"))
                        Button(language.text("返回")) { selectedSection = .monitoring }
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    SettingsView(catalog: catalog, updates: updates)
                }
            }
        }
        .frame(minWidth: 740, minHeight: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .toolbar {
            if selectedSection == .monitoring, let version = updates.availableVersion {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: updates.checkForUpdates) {
                        Label(language.text("有可用更新"), systemImage: "arrow.down.circle")
                            .labelStyle(.titleAndIcon)
                    }
                    .help(language.text("版本 \(version) 可用，点击检查更新"))
                    .accessibilityIdentifier("available-app-update")
                    .disabled(!updates.canCheckForUpdates || catalog.isTerminating)
                }
            }
        }
        .disabled(catalog.isTerminating)
        .background(MainWindowConfiguration(goToParent: selectedSection == .monitoring ? {
            catalog.selectedModel.goToParent()
        } : nil))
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
}

private struct MainWindowConfiguration: NSViewRepresentable {
    var goToParent: (() -> Void)?

    func makeNSView(context: Context) -> WindowAttachment { WindowAttachment() }
    func updateNSView(_ view: WindowAttachment, context: Context) { view.goToParent = goToParent }

    final class WindowAttachment: NSView {
        var goToParent: (() -> Void)?
        private var navigationKeys: Any?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let navigationKeys { NSEvent.removeMonitor(navigationKeys) }
            guard let window else { navigationKeys = nil; return }
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.initialFirstResponder = self
            navigationKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                guard let self, event.window === self.window,
                      modifiers == .command, event.specialKey == .upArrow, let goToParent = self.goToParent else { return event }
                goToParent()
                return nil
            }
        }

        deinit { if let navigationKeys { NSEvent.removeMonitor(navigationKeys) } }
    }
}
