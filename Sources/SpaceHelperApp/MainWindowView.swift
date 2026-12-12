import AppKit
import Combine
import SwiftUI

private let titleBarHeight: CGFloat = 36

struct MainWindowView: View {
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
        VStack(spacing: 0) {
            titleBar
            ScaledWindowContent(scale: catalog.interfaceScale) {
                if selectedSection == .settings {
                    SettingsView(catalog: catalog, updates: updates)
                } else if let model = catalog.currentModel {
                    ContentView(catalog: catalog, model: model)
                } else {
                    emptyMonitoring
                }
            }
        }
        .frame(minWidth: 740, minHeight: 560 + titleBarHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea(.container, edges: .top)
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

    private var titleBar: some View {
        HStack(spacing: 4) {
            if selectedSection == .settings {
                Text(language.text("设置")).font(zoom.headline)
                Spacer()
                TitleBarButton(symbol: "chevron.left", title: language.text("返回")) {
                    selectedSection = .monitoring
                }
                .accessibilityIdentifier("back-to-monitoring")
            } else {
                if let model = catalog.currentModel {
                    MonitoringTitleBar(catalog: catalog, model: model,
                                       addCustomLocation: { showsAddLocation = true },
                                       searchExpanded: searchExpanded, searchFocusRequest: searchFocusRequest,
                                       expandSearch: { _ = expandSearch() }, dismissSearch: { _ = dismissSearch() })
                } else {
                    Text("Space Helper").font(zoom.headline)
                    Spacer()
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
        .padding(.leading, 88)
        .padding(.trailing, 10)
        .padding(.top, 4)
        .frame(height: titleBarHeight)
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

struct TitleBarButton: View {
    let symbol: String
    let title: String
    var help: String? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .opacity(hovering ? 1 : 0.65)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(BrowseButtonStyle(tint: .primary))
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .help(help ?? title)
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
        private var titleDrag: TitleBarDrag?

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            titleDrag = nil
            guard let window else { eventMonitor = nil; return }
            window.collectionBehavior.insert(.fullScreenPrimary)
            // Let AppKit center the traffic lights on the 40 pt compact toolbar.
            // The interactive controls stay in SwiftUI so they share the app's zoom.
            window.toolbarStyle = .unifiedCompact
            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "SpaceHelper.main")
                toolbar.displayMode = .iconOnly
                toolbar.sizeMode = .small
                window.toolbar = toolbar
            }
            window.titlebarSeparatorStyle = .none
            window.initialFirstResponder = self
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                if event.type == .keyDown { return self.handleKey(event) ? nil : event }
                self.trackTitleDrag(event)
                return event
            }
        }

        private func trackTitleDrag(_ event: NSEvent) {
            let previous = titleDrag
            titleDrag = nil
            guard let window, event.window === window, window.attachedSheet == nil,
                  !window.styleMask.contains(.fullScreen) else { return }
            if event.type == .leftMouseDown {
                let point = window.convertPoint(toScreen: event.locationInWindow)
                titleDrag = TitleBarDrag(frame: window.frame, point: point)
            } else if let previous, previous.frame.origin != window.frame.origin {
                let point = NSEvent.mouseLocation
                guard let target = NSScreen.screens.first(where: { $0.frame.contains(point) }),
                      let origin = previous.correctedTopLeft(frame: window.frame, point: point,
                                                            screen: target.frame, visible: target.visibleFrame) else { return }
                window.setFrameTopLeftPoint(origin)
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

// A native move can rebase the frame when displays change. Keep native dragging
// and tiling, correcting only a lost titlebar grip at release, in screen points.
struct TitleBarDrag {
    let frame: CGRect
    let point: CGPoint

    init?(frame: CGRect, point: CGPoint) {
        guard frame.contains(point), frame.maxY - point.y <= titleBarHeight else { return nil }
        self.frame = frame
        self.point = point
    }

    func correctedTopLeft(frame current: CGRect, point end: CGPoint, screen: CGRect, visible: CGRect) -> CGPoint? {
        guard current.size == frame.size, current.origin != frame.origin,
              !screen.contains(point), visible.insetBy(dx: 8, dy: 8).contains(end) else { return nil }
        let desired = CGPoint(x: end.x - (point.x - frame.minX),
                              y: min(visible.maxY, end.y + (frame.maxY - point.y)))
        guard abs(desired.x - current.minX) > 2 || abs(desired.y - current.maxY) > 2 else { return nil }
        return desired
    }

    static func checkPlacement() throws {
        let screen = CGRect(x: -300, y: 900, width: 2000, height: 1200)
        let visible = screen.insetBy(dx: 0, dy: 30)
        let start = CGRect(x: 100, y: 100, width: 740, height: 640)
        let end = CGPoint(x: 320, y: 1800)
        let target = CGRect(x: 120, y: 1180, width: 740, height: 640)
        guard let drag = Self(frame: start, point: CGPoint(x: 300, y: 720)) else {
            throw SelfTest.Failure("Titlebar grip not captured")
        }
        func placement(_ frame: CGRect, at point: CGPoint) -> CGPoint? {
            drag.correctedTopLeft(frame: frame, point: point, screen: screen, visible: visible)
        }
        guard placement(target.offsetBy(dx: 41, dy: 0), at: end) == CGPoint(x: 120, y: 1820),
              placement(target.offsetBy(dx: 0, dy: -70), at: end) == CGPoint(x: 120, y: 1820),
              placement(target, at: end) == nil, placement(visible, at: end) == nil,
              placement(target, at: CGPoint(x: 320, y: visible.maxY - 1)) == nil,
              drag.correctedTopLeft(frame: target, point: end, screen: screen.union(start), visible: visible) == nil,
              Self(frame: start, point: CGPoint(x: 300, y: 600)) == nil else {
            throw SelfTest.Failure("Unexpected cross-display titlebar position")
        }
        print("TITLEBAR_DRAG PASS (grip, cross-display, same display, edges and resizing)")
    }
}
