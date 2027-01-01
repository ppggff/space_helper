import AppKit
import Combine

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let catalog: MonitoringCatalog
    private var statusItem: NSStatusItem?
    private let reopenWindow: () -> Void
    private let showMonitoring: () -> Void
    private let showSettings: () -> Void
    private let addLocation: () -> Void
    private var subscriptions: Set<AnyCancellable> = []
    private var presentation: StatusItemGraphic?
    private var lastReadings: StatusItemReadings?
    private var lastLanguage: InterfaceLanguage?
    private let menu = NSMenu()

    init(catalog: MonitoringCatalog, openWindow: @escaping () -> Void, showMonitoring: @escaping () -> Void,
         showSettings: @escaping () -> Void,
         addLocation: @escaping () -> Void) {
        self.catalog = catalog
        reopenWindow = openWindow
        self.showMonitoring = showMonitoring
        self.showSettings = showSettings
        self.addLocation = addLocation
        super.init()

        menu.delegate = self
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

    static func requestsMenu(_ type: NSEvent.EventType?, modifiers: NSEvent.ModifierFlags) -> Bool {
        type == .rightMouseUp || modifiers.contains(.control)
    }

    @objc private func activateStatusItem(_ button: NSStatusBarButton) {
        guard !catalog.isTerminating else { return }
        let event = NSApp.currentEvent
        if Self.requestsMenu(event?.type, modifiers: event?.modifierFlags ?? []) {
            button.highlight(true)
            defer { button.highlight(false) }
            let edge = button.isFlipped ? button.bounds.maxY : button.bounds.minY
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: edge), in: button)
        } else {
            openMonitoring()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let language = catalog.interfaceLanguage
        let warnings = catalog.statusItemReadings.alerts
        if !warnings.isEmpty {
            for warning in warnings {
                let item = NSMenuItem(title: warning.text(language), action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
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
        guard catalog.statusItemPreferences.isVisible else {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
                presentation = nil
                lastReadings = nil
            }
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.imagePosition = .imageOnly
                button.imageScaling = .scaleNone
                button.target = self
                button.action = #selector(activateStatusItem(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            }
            statusItem = item
        }
        guard let statusItem, let button = statusItem.button else { return }
        let readings = catalog.statusItemReadings
        let next = StatusItemGraphic(preferences: catalog.statusItemPreferences, readings: readings)
        if next != presentation {
            let graphic = next.image()
            let length = StatusItemGraphic.buttonWidth(for: graphic)
            if statusItem.length != length { statusItem.length = length }
            button.image = graphic
            presentation = next
        }
        let language = catalog.interfaceLanguage
        if lastReadings != readings || lastLanguage != language {
            let label = readings.summary(in: language)
            button.toolTip = label + "\n" + language.text("单击打开主窗口，右键显示菜单")
            button.setAccessibilityLabel(language.text("打开 Space Helper 主窗口") + " · " + label)
            lastReadings = readings
            lastLanguage = language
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

    @objc private func openSettings() {
        guard !catalog.isTerminating else { return }
        showSettings()
        openMainWindow()
    }

    @objc func openMonitoring() {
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
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }
}
