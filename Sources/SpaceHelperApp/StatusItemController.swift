import AppKit
import Combine

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let catalog: MonitoringCatalog
    private let statusItem: NSStatusItem
    private let reopenWindow: () -> Void
    private let showMonitoring: () -> Void
    private let showSettings: () -> Void
    private let addLocation: () -> Void
    private var subscriptions: Set<AnyCancellable> = []
    private var presentation: Presentation?

    private struct Presentation: Equatable {
        let icon: StatusItemPreferences.Icon
        let metrics: [StatusItemPreferences.Metric]
        let values: [String]
    }

    init(catalog: MonitoringCatalog, openWindow: @escaping () -> Void, showMonitoring: @escaping () -> Void,
         showSettings: @escaping () -> Void,
         addLocation: @escaping () -> Void) {
        self.catalog = catalog
        reopenWindow = openWindow
        self.showMonitoring = showMonitoring
        self.showSettings = showSettings
        self.addLocation = addLocation
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageOnly
        catalog.refreshStatusItemCapacity()
        refresh()
        catalog.statusItemUpdates.sink { [weak self] in self?.refresh() }.store(in: &subscriptions)
        catalog.$statusItemPreferences.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                self?.catalog.refreshStatusItemCapacity()
                self?.refresh()
            }
        }.store(in: &subscriptions)
        catalog.$interfaceLanguage.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }.store(in: &subscriptions)
        Timer.publish(every: 15, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            self?.catalog.refreshMountedDisks()
            self?.catalog.refreshStatusItemCapacity()
            self?.refresh()
        }.store(in: &subscriptions)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let language = catalog.interfaceLanguage
        addItem(language.text("打开主窗口"), action: #selector(openMonitoring), to: menu)
        addItem(language.text("设置…"), action: #selector(openSettings), to: menu)
        if !catalog.hasCustomLocations {
            addItem(language.text("添加自定义位置…"), action: #selector(openAddLocation), to: menu)
        }
    }

    private func addItem(_ title: String, action: Selector, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = !catalog.isTerminating
        menu.addItem(item)
    }

    private func refresh() {
        guard let button = statusItem.button else { return }
        let preferences = catalog.statusItemPreferences
        let metrics = catalog.locations.isEmpty ? [] : preferences.metrics
        let values = metrics.map { catalog.statusItemValue($0, preferences: preferences) }
        let next = Presentation(icon: preferences.icon, metrics: metrics, values: values)
        if next != presentation {
            let graphic = Self.graphic(for: next)
            // The metric's format determines the column width. Reading a longer
            // value or temporarily showing a dash never moves the status item.
            statusItem.length = ceil(graphic.size.width) + 12
            button.image = graphic
            presentation = next
        }
        let language = catalog.interfaceLanguage
        let readings = zip(metrics, values).map { "\(language.text($0.title)) \($1)" }
        let label = ([language.text("Space Helper 菜单栏菜单")] + readings).joined(separator: " · ")
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    private static func graphic(for presentation: Presentation) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: presentation.metrics.count == 2 ? 9 : 12, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        let valueWidth = presentation.metrics.flatMap(\.widthSamples).map {
            ceil(($0 as NSString).size(withAttributes: attributes).width)
        }.max() ?? 0
        let iconWidth: CGFloat = 20
        let height: CGFloat = 22
        let width = iconWidth + (valueWidth > 0 ? 4 + valueWidth : 0)
        let icon: NSImage?
        if presentation.icon == .treemap,
           let url = AppResources.bundle.url(forResource: "MenuTreemap", withExtension: "pdf"),
           let custom = NSImage(contentsOf: url) {
            icon = custom
        } else {
            icon = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: nil)
        }
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            icon?.draw(in: NSRect(x: 0, y: 2, width: iconWidth, height: 18))
            for (row, value) in presentation.values.enumerated() {
                let text = value as NSString
                let size = text.size(withAttributes: attributes)
                let middle = presentation.values.count == 1 ? height / 2 : height - (CGFloat(row) + 0.5) * 11
                text.draw(at: NSPoint(x: width - size.width, y: middle - size.height / 2), withAttributes: attributes)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    static func checkNumberWidths() throws {
        for metric in StatusItemPreferences.Metric.allCases {
            let compact = StatusItemPreferences.Metric.compactBytes(-12_400_000, rate: true)
            let first = graphic(for: Presentation(icon: .treemap, metrics: [.diskUsage, metric], values: ["9%", "—"]))
            let last = graphic(for: Presentation(icon: .treemap, metrics: [.diskUsage, metric],
                                                 values: ["100%", metric == .locationRate ? compact : metric.widthSamples[0]]))
            guard first.size == last.size else {
                throw SelfTest.Failure("Status item width changed when a reading changed")
            }
        }
        print("STATUS_ITEM_LAYOUT PASS (fixed width with two independently configured readings)")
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

    @objc private func openSettings() {
        guard !catalog.isTerminating else { return }
        showSettings()
        openMainWindow()
    }

    @objc private func openMonitoring() {
        guard !catalog.isTerminating else { return }
        showMonitoring()
        openMainWindow()
    }

    @objc private func openAddLocation() {
        guard !catalog.isTerminating else { return }
        addLocation()
        openMainWindow()
    }

    deinit {
        NSStatusBar.system.removeStatusItem(statusItem)
    }
}
