import AppKit
import Combine

@MainActor
final class StatusItemController: NSObject {
    private let catalog: MonitoringCatalog
    private let statusItem: NSStatusItem
    private let reopenWindow: () -> Void
    private var changeSubscription: AnyCancellable?
    private var languageSubscription: AnyCancellable?
    private var volumeSubscription: AnyCancellable?

    init(catalog: MonitoringCatalog, openWindow: @escaping () -> Void) {
        self.catalog = catalog
        reopenWindow = openWindow
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        guard let button = statusItem.button else { return }
        if let url = AppResources.bundle.url(forResource: "MenuTreemap", withExtension: "pdf"),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: 20, height: 18)
            image.isTemplate = true
            button.image = image
        }
        button.imagePosition = .imageLeading
        button.title = "100%"
        statusItem.length = ceil(button.fittingSize.width)
        button.target = self
        button.action = #selector(openMainWindow)
        changeSubscription = catalog.statusItemTitle.sink { [weak button] title in
            button?.title = title
        }
        languageSubscription = catalog.$interfaceLanguage.sink { [weak button] language in
            button?.toolTip = language.text("打开 Space Helper 主窗口")
            button?.image?.accessibilityDescription = language.text("Space Helper 磁盘使用率")
        }
        catalog.selectedModel.updateVolumeCapacity()
        volumeSubscription = Timer.publish(every: 15, on: .main, in: .common).autoconnect().sink { [weak catalog] _ in
            catalog?.selectedModel.updateVolumeCapacity()
        }
    }

    @objc func openMainWindow() {
        guard !catalog.isTerminating else { return }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            reopenWindow()
        }
    }

    deinit {
        changeSubscription?.cancel()
        NSStatusBar.system.removeStatusItem(statusItem)
    }
}
