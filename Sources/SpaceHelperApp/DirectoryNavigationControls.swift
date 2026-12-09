import AppKit
import Combine
import SwiftUI

struct DirectoryNavigationButtons: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var model: IndexViewModel

    var body: some View {
        HStack(spacing: 2) {
            button("后退", icon: "chevron.left", enabled: model.canGoBack, action: model.goBack)
            button("前进", icon: "chevron.right", enabled: model.canGoForward, action: model.goForward)
        }
        .controlSize(.mini)
        .fixedSize()
    }

    private func button(_ title: String.LocalizationValue, icon: String, enabled: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .frame(width: 16, height: 18)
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
        var symbol: String { self == .back ? "chevron.left" : "chevron.right" }
    }

    private var horizontalTravel: CGFloat = 0
    private var verticalTravel: CGFloat = 0

    mutating func add(horizontal: CGFloat, vertical: CGFloat, naturalScrolling: Bool) {
        horizontalTravel += naturalScrolling ? horizontal : -horizontal
        verticalTravel += abs(vertical)
    }

    var displacement: CGFloat {
        let distance = abs(horizontalTravel)
        return distance >= 6 && distance >= verticalTravel * 1.2 ? horizontalTravel : 0
    }

    var direction: Direction? {
        abs(displacement) >= 28 ? Direction(displacement: displacement) : nil
    }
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

enum DashboardSwipePage: Equatable {
    case directory(String)
    case interval(directory: String, value: ChangeInterval)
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
                scrollChart = nil
                return event
            }
            if !event.momentumPhase.isEmpty {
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
            route(phase: event.phase, startingIn: pane, horizontal: event.scrollingDeltaX,
                  vertical: event.scrollingDeltaY, naturalScrolling: event.isDirectionInvertedFromDevice)
            return event
        }

        func route(phase: NSEvent.Phase, startingIn pane: DashboardPane?, horizontal: CGFloat,
                   vertical: CGFloat, naturalScrolling: Bool) {
            switch phase {
            case .began:
                finishGesture(nil)
                guard let pane else { return }
                gesture = (pane, DirectorySwipeGesture())
                report?(DashboardSwipeEvent(pane: pane, update: .began))
            case .changed, .ended: break
            case .cancelled:
                finishGesture(nil)
                return
            default: return
            }

            gesture?.movement.add(horizontal: horizontal, vertical: vertical, naturalScrolling: naturalScrolling)
            if phase == .ended {
                finishGesture(gesture?.movement.direction)
            } else if let gesture {
                report?(DashboardSwipeEvent(pane: gesture.pane, update: .moved(gesture.movement.displacement)))
            }
        }

        private func finishGesture(_ direction: DirectorySwipeGesture.Direction?) {
            guard let active = gesture else { return }
            gesture = nil
            report?(DashboardSwipeEvent(pane: active.pane, update: .ended(direction)))
        }
    }
}

struct DashboardSwipePanel<Trailing: View, Content: View>: View {
    enum Mode {
        case directories, intervals
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: IndexViewModel
    var mode: Mode = .directories
    let swipeUpdates: AnyPublisher<DirectorySwipeUpdate, Never>
    let title: String
    var storageScope: Binding<DashboardStorageScope>? = nil
    var allowsSwipe = true
    var diskInterval: Binding<ChangeInterval>? = nil
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @State private var motion = Motion.idle
    @State private var gestureSource: DashboardSwipePage?

    private struct Navigation: Equatable {
        let direction: DirectorySwipeGesture.Direction
        let source: DashboardSwipePage
        let destination: DashboardSwipePage
    }

    private enum Motion: Equatable {
        case idle
        case following(CGFloat)
        case leaving(Navigation)
        case entering(Navigation)

        func offset(width: CGFloat) -> CGFloat {
            switch self {
            case .idle: 0
            case let .following(distance): min(width, max(-width, distance))
            case let .leaving(navigation): navigation.direction.sign * width
            case let .entering(navigation): -navigation.direction.sign * width
            }
        }

        var direction: DirectorySwipeGesture.Direction? {
            switch self {
            case .idle: nil
            case let .following(distance): DirectorySwipeGesture.Direction(displacement: distance)
            case let .leaving(navigation), let .entering(navigation): navigation.direction
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 2 * DashboardPanelMetrics.inset)
            let offset = motion.offset(width: width)
            PanelView(title: title, storageScope: storageScope, trailing: { trailing }) {
                ZStack {
                    if abs(offset) >= 24, let direction = motion.direction {
                        Image(systemName: direction.symbol)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: abs(offset))
                            .frame(maxWidth: .infinity, alignment: offset > 0 ? .leading : .trailing)
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                    }
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .opacity(suspendsDirectoryContent ? 0.62 : 1)
                        .allowsHitTesting(!suspendsDirectoryContent)
                        .accessibilityHidden(suspendsDirectoryContent)
                        .offset(x: offset)
                }
                .clipped()
            }
        }
        .onReceive(swipeUpdates, perform: receive)
        .onChange(of: currentPage) {
            gestureSource = nil
            switch motion {
            case let .entering(navigation) where navigation.destination == currentPage: break
            default: motion = .idle
            }
        }
        .onChange(of: visiblePage) { _, presented in
            if case let .entering(navigation) = motion, presented == navigation.destination {
                withAnimation(.easeOut(duration: 0.18)) { motion = .idle }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            gestureSource = nil
            if case .following = motion { settle() }
        }
        .onChange(of: ObjectIdentifier(model)) {
            gestureSource = nil
            motion = .idle
        }
        .onChange(of: reduceMotion) { motion = .idle }
        .onChange(of: allowsSwipe) {
            gestureSource = nil
            motion = .idle
        }
        .onDisappear {
            gestureSource = nil
            motion = .idle
        }
    }

    private func receive(_ update: DirectorySwipeUpdate) {
        if case .leaving = motion { return }
        if case .entering = motion { return }
        switch update {
        case .began:
            gestureSource = visiblePage
        case let .moved(distance):
            guard let gestureSource, gestureSource == visiblePage else { return }
            let direction = DirectorySwipeGesture.Direction(displacement: distance)
            let next: Motion = !reduceMotion && distance != 0 && destination(for: direction) != nil
                ? .following(distance)
                : .idle
            if motion != next { motion = next }
        case let .ended(direction):
            let source = gestureSource
            gestureSource = nil
            guard let source, source == visiblePage, let direction, let destination = destination(for: direction) else {
                settle()
                return
            }
            if reduceMotion {
                navigate(to: destination, direction: direction)
                return
            }
            let navigation = Navigation(direction: direction, source: currentPage, destination: destination)
            withAnimation(.easeOut(duration: 0.12), completionCriteria: .logicallyComplete) {
                motion = .leaving(navigation)
            } completion: {
                guard motion == .leaving(navigation) else { return }
                guard currentPage == navigation.source,
                      self.destination(for: direction) == destination else {
                    motion = .idle
                    return
                }
                // Both positions are outside the crop. Switch edges before applying the next page.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { motion = .entering(navigation) }
                navigate(to: destination, direction: direction)
            }
        }
    }

    private var currentPage: DashboardSwipePage {
        switch mode {
        case .directories: .directory(model.currentDirectoryPath)
        case .intervals: .interval(directory: diskInterval == nil ? model.currentDirectoryPath : "/",
                                  value: diskInterval?.wrappedValue ?? model.changeInterval)
        }
    }

    private var suspendsDirectoryContent: Bool {
        storageScope?.wrappedValue == .directory && model.isNavigating
    }

    private var visiblePage: DashboardSwipePage? {
        allowsSwipe && (diskInterval != nil || (model.isMonitoring && !model.isNavigating && model.query.isEmpty))
            ? currentPage : nil
    }

    private func destination(for direction: DirectorySwipeGesture.Direction) -> DashboardSwipePage? {
        guard visiblePage != nil else { return nil }
        switch mode {
        case .directories:
            let path = direction == .back ? model.previousDirectoryPath : model.nextDirectoryPath
            return path.map(DashboardSwipePage.directory)
        case .intervals:
            guard case .interval(let path, let interval) = currentPage else { return nil }
            return interval.adjacent(direction == .back ? -1 : 1).map {
                .interval(directory: path, value: $0)
            }
        }
    }

    private func navigate(to page: DashboardSwipePage, direction: DirectorySwipeGesture.Direction) {
        switch page {
        case .directory:
            if direction == .back { model.goBack() } else { model.goForward() }
        case let .interval(_, interval):
            if let diskInterval { diskInterval.wrappedValue = interval } else { model.changeInterval = interval }
        }
    }

    private func settle() {
        guard motion != .idle else { return }
        withAnimation(.easeOut(duration: 0.16)) { motion = .idle }
    }
}
