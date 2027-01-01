import AppKit
import Combine
import SpaceHelperCore
import SwiftUI

struct DirectoryNavigationButtons: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let canGoBack: Bool
    let canGoForward: Bool
    let goBack: () -> Void
    let goForward: () -> Void

    init(model: IndexViewModel) {
        self.init(canGoBack: model.canGoBack, canGoForward: model.canGoForward, goBack: model.goBack,
                  goForward: model.goForward)
    }

    init(canGoBack: Bool, canGoForward: Bool, goBack: @escaping () -> Void, goForward: @escaping () -> Void) {
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.goBack = goBack
        self.goForward = goForward
    }

    var body: some View {
        HStack(spacing: zoom.points(2)) {
            button("后退", icon: "chevron.left", enabled: canGoBack, action: goBack)
            button("前进", icon: "chevron.right", enabled: canGoForward, action: goForward)
        }
        .controlSize(zoom.miniControl)
        .fixedSize()
    }

    private func button(_ title: String.LocalizationValue, icon: String, enabled: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(zoom.caption2.weight(.semibold))
                .frame(width: zoom.points(16), height: zoom.points(18))
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .accessibilityLabel(language.text(title))
        .help(language.text(title))
    }
}

struct DirectorySwipeGesture {
    enum Direction: Equatable {
        case back, forward

        init(displacement: CGFloat) { self = displacement > 0 ? .back : .forward }
        var sign: CGFloat { self == .back ? 1 : -1 }
    }

    private var intent = TrendScrollIntent()
    private var travel: CGFloat = 0
    var isHorizontal: Bool { intent.isHorizontal }

    // Drop the preview when the fingers return to the starting position.
    var displacement: CGFloat { abs(travel) <= 8 ? 0 : travel }

    mutating func add(horizontal: CGFloat, vertical: CGFloat, naturalScrolling: Bool) {
        let movement = naturalScrolling ? horizontal : -horizontal
        if let delta = intent.advance(horizontal: movement, vertical: vertical) {
            travel += delta
        }
    }

    var direction: Direction? {
        abs(displacement) >= 28 ? Direction(displacement: displacement) : nil
    }
}

struct TimelineDirectoryNavigation {
    var path: String
    var history: DirectoryNavigationHistory

    mutating func open(_ destination: String, under root: String) {
        guard destination != path, PathRules.contains(destination, under: root) else { return }
        history.recordVisit(from: path)
        visit(destination)
    }

    mutating func follow(_ direction: DirectorySwipeGesture.Direction) {
        guard let destination = history.step(direction, from: path) else { return }
        visit(destination)
    }

    mutating func swipe(_ direction: DirectorySwipeGesture.Direction, under root: String, usingHistory: Bool) {
        if usingHistory {
            follow(direction)
        } else if let destination = history.swipeDestination(direction, root: root, current: path, usingHistory: false) {
            open(destination, under: root)
        }
    }

    private mutating func visit(_ destination: String) {
        path = destination
        history.trail.visit(destination)
    }
}

struct HistoricalDirectoryActions {
    let path: String
    let trail: DirectoryTrail
    let canGoBack: Bool
    let canGoForward: Bool
    let open: (String) -> Void
    let follow: (DirectorySwipeGesture.Direction) -> Void
    let swipe: (DirectorySwipeGesture.Direction, Bool) -> Void
}

enum DirectorySwipeUpdate {
    case began
    case moved(CGFloat)
    case ended(DirectorySwipeGesture.Direction?)
}

struct DashboardSwipeEvent {
    let pane: DashboardPane
    let update: DirectorySwipeUpdate
}

struct TrendScrollIntent {
    private enum Axis { case horizontal, vertical }
    private var axis: Axis?
    private var horizontalTravel: CGFloat = 0
    private var verticalTravel: CGFloat = 0

    var isHorizontal: Bool { axis == .horizontal }

    mutating func advance(horizontal: CGFloat, vertical: CGFloat) -> CGFloat? {
        if let axis { return axis == .horizontal ? horizontal : nil }
        horizontalTravel += horizontal
        verticalTravel += abs(vertical)
        if abs(horizontalTravel) >= 6 && abs(horizontalTravel) >= verticalTravel * 1.2 {
            axis = .horizontal
            return horizontalTravel
        }
        if verticalTravel >= 6 && verticalTravel >= abs(horizontalTravel) * 1.2 {
            axis = .vertical
        }
        return nil
    }
}

/// Observe the dashboard once and keep one owner for each complete gesture.
struct DashboardSwipeInput: NSViewRepresentable {
    let frames: [DashboardPane: CGRect]
    let chartInput: TrendChartInput
    let report: (DashboardSwipeEvent) -> Void

    func makeNSView(context: Context) -> Region { Region() }

    func updateNSView(_ view: Region, context: Context) {
        view.frames = frames
        view.chartInput = chartInput
        view.report = report
    }

    static func dismantleNSView(_ view: Region, coordinator: ()) {
        view.stopObserving()
        view.report = nil
    }

    static func pane(at point: CGPoint, frames: [DashboardPane: CGRect]) -> DashboardPane? {
        let matches = frames.filter { $0.value.contains(point) }
        return matches.count == 1 ? matches.keys.first : nil
    }

    final class Region: NSView {
        var frames: [DashboardPane: CGRect] = [:]
        weak var chartInput: TrendChartInput?
        var report: ((DashboardSwipeEvent) -> Void)?
        private var monitor: Any?
        private var gesture: (pane: DashboardPane, movement: DirectorySwipeGesture)?
        private weak var scrollChart: TrendChartGestureRegion.Region?
        private var chartScrollIntent: TrendScrollIntent?
        private var chartMomentum = false
        private var directoryMomentum = false

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stopObserving()
            super.viewWillMove(toWindow: newWindow)
        }

        fileprivate func stopObserving() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            gesture = nil
            chartScrollIntent = nil
            chartMomentum = false
            directoryMomentum = false
            scrollChart = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                return self.observe(event)
            }
        }

        private func chart(at event: NSEvent) -> TrendChartGestureRegion.Region? {
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point), frames[.changes]?.contains(point) == true,
                  let chart = chartInput?.region, chart.window === window,
                  chart.contains(windowPoint: event.locationInWindow) else { return nil }
            return chart
        }

        private func observe(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window else { return event }
            guard window.isKeyWindow, window.attachedSheet == nil else {
                finishGesture(nil)
                chartScrollIntent = nil
                chartMomentum = false
                directoryMomentum = false
                scrollChart = nil
                return event
            }
            if !event.momentumPhase.isEmpty {
                if directoryMomentum {
                    if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                        directoryMomentum = false
                    }
                    return nil
                }
                guard chartMomentum else { return event }
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                    chartMomentum = false
                    scrollChart = nil
                } else {
                    scrollChart?.scroll?(event.scrollingDeltaX)
                }
                return nil
            }
            if event.phase == .began {
                directoryMomentum = false
                scrollChart = chart(at: event)
                chartScrollIntent = scrollChart == nil ? nil : TrendScrollIntent()
                chartMomentum = false
                if chartScrollIntent != nil { finishGesture(nil) }
            }
            if var intent = chartScrollIntent {
                if event.phase != .cancelled, let delta = intent.advance(horizontal: event.scrollingDeltaX,
                                                                         vertical: event.scrollingDeltaY) {
                    scrollChart?.scroll?(delta)
                }
                if event.phase == .cancelled || event.phase == .ended {
                    chartScrollIntent = nil
                    chartMomentum = event.phase == .ended && intent.isHorizontal
                    if !chartMomentum { scrollChart = nil }
                } else {
                    chartScrollIntent = intent
                }
                return intent.isHorizontal ? nil : event
            }
            if event.phase.isEmpty, abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
               let chart = chart(at: event) {
                chart.scroll?(event.scrollingDeltaX)
                return nil
            }

            let pane: DashboardPane?
            if event.phase == .began, NSEvent.isSwipeTrackingFromScrollEventsEnabled,
               event.hasPreciseScrollingDeltas, !isHiddenOrHasHiddenAncestor {
                let point = convert(event.locationInWindow, from: nil)
                pane = visibleRect.contains(point) ? DashboardSwipeInput.pane(at: point, frames: frames) : nil
            } else {
                pane = nil
            }
            let horizontal = route(phase: event.phase, startingIn: pane, horizontal: event.scrollingDeltaX,
                                   vertical: event.scrollingDeltaY, naturalScrolling: event.isDirectionInvertedFromDevice)
            // Do not let the embedded vertical scroll views move during a page turn.
            if event.phase == .ended { directoryMomentum = horizontal }
            return horizontal ? nil : event
        }

        @discardableResult
        func route(phase: NSEvent.Phase, startingIn pane: DashboardPane?, horizontal: CGFloat,
                   vertical: CGFloat, naturalScrolling: Bool) -> Bool {
            switch phase {
            case .began:
                finishGesture(nil)
                guard let pane, pane != .changes else { return false }
                gesture = (pane, DirectorySwipeGesture())
            case .changed, .ended: break
            case .cancelled:
                let claimed = gesture?.movement.isHorizontal == true
                finishGesture(nil)
                return claimed
            default: return false
            }

            guard var active = gesture else { return false }
            let wasHorizontal = active.movement.isHorizontal
            active.movement.add(horizontal: horizontal, vertical: vertical, naturalScrolling: naturalScrolling)
            gesture = active
            if !wasHorizontal && active.movement.isHorizontal {
                report?(DashboardSwipeEvent(pane: active.pane, update: .began))
            }
            if phase == .ended {
                finishGesture(active.movement.direction)
            } else if active.movement.isHorizontal {
                report?(DashboardSwipeEvent(pane: active.pane, update: .moved(active.movement.displacement)))
            }
            return active.movement.isHorizontal
        }

        private func finishGesture(_ direction: DirectorySwipeGesture.Direction?) {
            guard let active = gesture else { return }
            gesture = nil
            if active.movement.isHorizontal {
                report?(DashboardSwipeEvent(pane: active.pane, update: .ended(direction)))
            }
        }
    }
}

// Only the offset depends on every trackpad event. Keep directory sorting,
// map layout and preview construction outside that update path.
private final class SwipeTranslation: ObservableObject {
    @Published var distance: CGFloat = 0
}

private struct SwipeOffset: ViewModifier {
    @ObservedObject var translation: SwipeTranslation
    let pageTravel: CGFloat
    var origin: CGFloat = 0

    func body(content: Content) -> some View {
        content.offset(x: origin + min(pageTravel, max(-pageTravel, translation.distance)))
    }
}

struct DashboardSwipePanel<Trailing: View, Content: View, Preview: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: IndexViewModel
    let swipeUpdates: AnyPublisher<DirectorySwipeUpdate, Never>
    let title: String
    var storageScope: Binding<DashboardStorageScope>? = nil
    var topInset = DashboardPanelMetrics.inset
    var allowsSwipe = true
    var usesVisitHistory = false
    var historicalNavigation: HistoricalDirectoryActions?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @ViewBuilder var preview: (DirectoryPresentation?) -> Preview

    private struct Slide {
        let id = UUID()
        let destination: String
        let direction: DirectorySwipeGesture.Direction
        var incoming: Preview
        var preparing: Bool
        var prepared: SwipeDestination?
        var commitsNavigation = false
        var animationFinished = false
    }

    @State private var translation = SwipeTranslation()
    @State private var slide: Slide?
    @State private var gestureSource: String?

    var body: some View {
        PanelView(title: title, storageScope: storageScope, topInset: topInset, trailing: { trailing }) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let pageTravel = width + zoom.points(DashboardPanelMetrics.inset)
                ZStack(alignment: .topLeading) {
                    content
                        .frame(width: width, height: geometry.size.height, alignment: .topLeading)
                        .clipped()
                        .modifier(SwipeOffset(translation: translation, pageTravel: pageTravel))
                        .allowsHitTesting(slide == nil)

                    if let slide {
                        slide.incoming
                            .frame(width: width, height: geometry.size.height, alignment: .topLeading)
                            .clipped()
                            .modifier(SwipeOffset(translation: translation, pageTravel: pageTravel,
                                                  origin: -slide.direction.sign * pageTravel))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .clipped()
                .onReceive(swipeUpdates) { receive($0, pageTravel: pageTravel) }
            }
        }
        .task(id: slide?.id) {
            guard let page = slide, page.preparing else { return }
            let prepared = await model.prepareSwipe(to: page.destination)
            guard !Task.isCancelled, slide?.id == page.id else { return }
            slide?.preparing = false
            slide?.prepared = prepared
            if slide?.animationFinished == true {
                finishSlide()
            } else if let prepared, model.directoryPresentation(for: page.destination) == nil {
                slide?.incoming = preview(prepared.content)
            }
        }
        .onChange(of: model.currentDirectoryPath) {
            if let gestureSource, gestureSource != model.currentDirectoryPath { reset() }
        }
        .onChange(of: ObjectIdentifier(model)) { reset() }
        .onChange(of: historicalNavigation?.path) { reset() }
        .onChange(of: model.query.isEmpty) { reset() }
        .onChange(of: reduceMotion) { reset() }
        .onChange(of: allowsSwipe) { reset() }
        .onChange(of: usesVisitHistory) { reset() }
        .onDisappear(perform: reset)
    }

    private func reset() {
        gestureSource = nil
        slide = nil
        if translation.distance != 0 { translation.distance = 0 }
    }

    private func receive(_ update: DirectorySwipeUpdate, pageTravel: CGFloat) {
        switch update {
        case .began:
            finishSlide()
            gestureSource = allowsSwipe && model.query.isEmpty ? historicalNavigation?.path ?? model.currentDirectoryPath : nil
        case let .moved(distance):
            guard historicalNavigation == nil, let source = gestureSource,
                  source == model.currentDirectoryPath, !reduceMotion else { return }
            let direction = DirectorySwipeGesture.Direction(displacement: distance)
            if distance == 0 || slide?.direction != direction {
                guard distance != 0, let destination = model.directorySwipeDestination(direction, usingHistory: usesVisitHistory) else {
                    if slide != nil {
                        slide = nil
                        translation.distance = 0
                    }
                    return
                }
                slide = Slide(destination: destination, direction: direction,
                              incoming: preview(model.directoryPresentation(for: destination)),
                              preparing: model.canBrowseIndex && !usesVisitHistory)
            }
            let offset = min(pageTravel, max(-pageTravel, distance))
            if translation.distance != offset { translation.distance = offset }
        case let .ended(direction):
            if let historicalNavigation {
                let canNavigate = gestureSource == historicalNavigation.path
                reset()
                if canNavigate, let direction { historicalNavigation.swipe(direction, usesVisitHistory) }
                return
            }
            guard let source = gestureSource, source == model.currentDirectoryPath else { return }
            guard let direction, let destination = model.directorySwipeDestination(direction, usingHistory: usesVisitHistory) else {
                settle(at: 0, pageTravel: pageTravel)
                return
            }
            guard slide?.destination == destination, slide?.direction == direction, !reduceMotion else {
                reset()
                commit(direction, destination: destination, prepared: nil)
                return
            }
            slide?.commitsNavigation = true
            settle(at: pageTravel * direction.sign, pageTravel: pageTravel)
        }
    }

    // Keep both pages mounted through the animation. Updating the directory
    // also rebuilds the other panels and must not interrupt the slide.
    private func finishSlide() {
        let page = slide
        let shouldNavigate = gestureSource == model.currentDirectoryPath
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            reset()
            guard let page, page.commitsNavigation, shouldNavigate else { return }
            commit(page.direction, destination: page.destination, prepared: page.prepared)
        }
    }

    private func commit(_ direction: DirectorySwipeGesture.Direction, destination: String, prepared: SwipeDestination?) {
        if usesVisitHistory {
            guard model.directorySwipeDestination(direction, usingHistory: true) == destination else { return }
            model.followHistory(direction)
        } else if let prepared {
            model.openPreparedDirectory(prepared)
        } else {
            model.openDirectory(destination)
        }
    }

    private func didSettle() {
        if slide?.commitsNavigation == true && slide?.preparing == true {
            slide?.animationFinished = true
        } else {
            finishSlide()
        }
    }

    private func settle(at distance: CGFloat, pageTravel: CGFloat) {
        guard let id = slide?.id, translation.distance != distance else {
            didSettle()
            return
        }
        let remaining = abs(distance - translation.distance) / pageTravel
        let duration = 0.10 + 0.14 * remaining
        withAnimation(.timingCurve(0.22, 0.4, 0.3, 1, duration: duration), completionCriteria: .logicallyComplete) {
            translation.distance = distance
        } completion: {
            if slide?.id == id { didSettle() }
        }
    }
}

extension SelfTest {
    @MainActor static func verifySwipeRendering() throws {
        let model = IndexViewModel(snapshotURL: URL(fileURLWithPath: "/fixture/index.shidx"))
        model.rootPath = "/fixture"
        model.openDirectory("/fixture/child")
        let updates = PassthroughSubject<DirectorySwipeUpdate, Never>()
        var previews = 0
        let panel = DashboardSwipePanel(model: model, swipeUpdates: updates.eraseToAnyPublisher(),
                                        title: "Test", trailing: { EmptyView() }, content: { Text("Current") }) { _ in
            let _ = previews += 1
            Text("Previous")
        }
        let host = NSHostingView(rootView: panel.frame(width: 500, height: 300))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 300)
        host.layoutSubtreeIfNeeded()
        updates.send(.began)
        var layoutMS: [Double] = []
        for position in 1...120 {
            let started = ProcessInfo.processInfo.systemUptime
            updates.send(.moved(CGFloat(position)))
            host.layoutSubtreeIfNeeded()
            layoutMS.append((ProcessInfo.processInfo.systemUptime - started) * 1000)
        }
        layoutMS.sort()
        print("SWIPE_LAYOUT samples=120 p50_ms=\(layoutMS[59]) p95_ms=\(layoutMS[113]) max_ms=\(layoutMS[119])")
        guard previews <= 1 else { throw Failure("Rebuilt the directory preview during a swipe") }
        updates.send(.ended(.back))
        host.layoutSubtreeIfNeeded()
        // A second gesture must finish the pending navigation exactly once.
        updates.send(.began)
        host.layoutSubtreeIfNeeded()
        guard previews <= 1, model.currentDirectoryPath == model.rootPath else {
            throw Failure("The hosted panel did not navigate to the previous directory")
        }
        let rapidUpdates = PassthroughSubject<DirectorySwipeUpdate, Never>()
        let rapid = DashboardSwipePanel(model: model, swipeUpdates: rapidUpdates.eraseToAnyPublisher(),
                                        title: "Rapid", usesVisitHistory: true, trailing: { EmptyView() },
                                        content: { Text("Current") }) { _ in Text("History") }
        let rapidHost = NSHostingView(rootView: rapid.frame(width: 500, height: 300))
        rapidHost.frame = host.frame
        rapidHost.layoutSubtreeIfNeeded()
        let deep = "/fixture/one/two/three"
        model.openDirectory(deep)
        for (direction, delta, expected) in [(DirectorySwipeGesture.Direction.back, CGFloat(80), "/fixture"),
                                             (.forward, -80, deep)] {
            rapidUpdates.send(.began)
            rapidUpdates.send(.moved(delta))
            rapidUpdates.send(.ended(direction))
            rapidUpdates.send(.began)
            rapidHost.layoutSubtreeIfNeeded()
            guard model.currentDirectoryPath == expected else { throw Failure("Rapid swipe did not follow click history") }
        }
        let ancestor = "/fixture/one/two"
        for usesHistory in [false, true] {
            var directory = TimelineDirectoryNavigation(path: deep, history: model.directoryNavigationHistory)
            for (direction, expected) in [(DirectorySwipeGesture.Direction.back, usesHistory ? model.rootPath : ancestor),
                                          (.forward, deep)] {
                let historicalUpdates = PassthroughSubject<DirectorySwipeUpdate, Never>()
                let navigation = HistoricalDirectoryActions(path: directory.path, trail: directory.history.trail,
                                                            canGoBack: !directory.history.back.isEmpty,
                                                            canGoForward: !directory.history.forward.isEmpty,
                                                            open: { _ in }, follow: { _ in }) { direction, useHistory in
                    directory.swipe(direction, under: "/fixture", usingHistory: useHistory)
                }
                var historicalPreviews = 0
                let historical = DashboardSwipePanel(model: model, swipeUpdates: historicalUpdates.eraseToAnyPublisher(),
                                                     title: "Historical", usesVisitHistory: usesHistory,
                                                     historicalNavigation: navigation, trailing: { EmptyView() },
                                                     content: { Text("Current") }) { _ in
                    let _ = historicalPreviews += 1
                    Text("Preview")
                }
                let host = NSHostingView(rootView: historical.frame(width: 500, height: 300))
                host.frame = rapidHost.frame
                host.layoutSubtreeIfNeeded()
                historicalUpdates.send(.began)
                historicalUpdates.send(.moved(80 * direction.sign))
                historicalUpdates.send(.ended(direction))
                host.layoutSubtreeIfNeeded()
                guard directory.path == expected, model.currentDirectoryPath == deep, historicalPreviews == 0 else {
                    throw Failure("Historical swiping did not use the active directory trail")
                }
            }
        }
        print("SWIPE_RENDERING PASS (120 updates, \(previews) preview builds including release)")
    }
}
