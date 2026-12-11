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
                guard let pane, pane != .changes else { return }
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

struct DashboardSwipePanel<Trailing: View, Content: View, Preview: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: IndexViewModel
    let swipeUpdates: AnyPublisher<DirectorySwipeUpdate, Never>
    let title: String
    var storageScope: Binding<DashboardStorageScope>? = nil
    var allowsSwipe = true
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content
    @ViewBuilder var preview: (DirectoryPresentation?) -> Preview

    private struct Slide {
        let id = UUID()
        let destination: String
        let direction: DirectorySwipeGesture.Direction
        var distance: CGFloat
        var finishing = false
        var outgoing: DirectoryPresentation?
    }

    @State private var slide: Slide?
    @State private var gestureSource: String?

    var body: some View {
        PanelView(title: title, storageScope: storageScope, trailing: { trailing }) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let distance = min(width, max(-width, slide?.distance ?? 0))
                let committed = slide.map { model.currentDirectoryPath == $0.destination } ?? false
                ZStack(alignment: .topLeading) {
                    Group {
                        if committed { preview(slide?.outgoing) }
                        else { content }
                    }
                    .frame(width: width, height: geometry.size.height, alignment: .topLeading)
                    .offset(x: distance)
                    .allowsHitTesting(!committed)
                    .accessibilityHidden(committed)

                    if let slide {
                        Group {
                            if committed { content }
                            else { preview(model.directoryPresentation(for: slide.destination)) }
                        }
                        .frame(width: width, height: geometry.size.height, alignment: .topLeading)
                        .offset(x: distance - slide.direction.sign * width)
                        .allowsHitTesting(committed)
                        .accessibilityHidden(!committed)
                    }
                }
                .clipped()
                .onReceive(swipeUpdates) { receive($0, width: width) }
            }
        }
        .onChange(of: model.currentDirectoryPath) {
            gestureSource = nil
            if slide?.finishing != true || slide?.destination != model.currentDirectoryPath { slide = nil }
        }
        .onChange(of: ObjectIdentifier(model)) { reset() }
        .onChange(of: model.query.isEmpty) { reset() }
        .onChange(of: reduceMotion) { reset() }
        .onChange(of: allowsSwipe) { reset() }
        .onDisappear(perform: reset)
    }

    private func reset() {
        gestureSource = nil
        slide = nil
    }

    private func receive(_ update: DirectorySwipeUpdate, width: CGFloat) {
        switch update {
        case .began:
            slide = nil
            gestureSource = allowsSwipe && model.query.isEmpty ? model.currentDirectoryPath : nil
        case let .moved(distance):
            guard let source = gestureSource, source == model.currentDirectoryPath, !reduceMotion else { return }
            let direction = DirectorySwipeGesture.Direction(displacement: distance)
            guard distance != 0, let destination = destination(for: direction) else {
                slide = nil
                return
            }
            if slide?.destination != destination || slide?.direction != direction {
                slide = Slide(destination: destination, direction: direction, distance: distance)
            } else {
                slide?.distance = distance
            }
        case let .ended(direction):
            let source = gestureSource
            gestureSource = nil
            guard let source, source == model.currentDirectoryPath,
                  let direction, let destination = destination(for: direction) else {
                if slide?.finishing == false { settle(at: 0) }
                return
            }
            if slide?.destination == destination, slide?.direction == direction, !reduceMotion {
                slide?.outgoing = model.directoryPresentation(for: source)
                slide?.finishing = true
                navigate(direction)
                settle(at: width * direction.sign)
            } else {
                slide = nil
                navigate(direction)
            }
        }
    }

    private func destination(for direction: DirectorySwipeGesture.Direction) -> String? {
        direction == .back ? model.previousDirectoryPath : model.nextDirectoryPath
    }

    private func navigate(_ direction: DirectorySwipeGesture.Direction) {
        if direction == .back { model.goBack() } else { model.goForward() }
    }

    private func settle(at distance: CGFloat) {
        guard let id = slide?.id else { return }
        slide?.finishing = true
        withAnimation(.easeOut(duration: 0.16), completionCriteria: .logicallyComplete) {
            slide?.distance = distance
        } completion: {
            if slide?.id == id { slide = nil }
        }
    }
}
