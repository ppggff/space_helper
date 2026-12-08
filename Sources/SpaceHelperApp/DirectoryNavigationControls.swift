import AppKit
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
    enum Direction { case back, forward }

    private var horizontalTravel: CGFloat = 0
    private var verticalTravel: CGFloat = 0

    mutating func add(horizontal: CGFloat, vertical: CGFloat, naturalScrolling: Bool) {
        horizontalTravel += naturalScrolling ? horizontal : -horizontal
        verticalTravel += abs(vertical)
    }

    var direction: Direction? {
        let distance = abs(horizontalTravel)
        guard distance >= 28, distance >= verticalTravel * 1.2 else { return nil }
        return horizontalTravel > 0 ? .back : .forward
    }
}

/// Observe a trackpad gesture over this panel without intercepting its normal scrolling.
struct DirectorySwipeRegion: NSViewRepresentable {
    let model: IndexViewModel

    func makeNSView(context: Context) -> Region { Region() }

    func updateNSView(_ view: Region, context: Context) { view.model = model }

    static func dismantleNSView(_ view: Region, coordinator: ()) { view.stopObserving() }

    final class Region: NSView {
        weak var model: IndexViewModel? {
            didSet { if oldValue !== model { gesture = nil } }
        }
        private var monitor: Any?
        private var gesture: (directory: String, movement: DirectorySwipeGesture)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stopObserving()
            super.viewWillMove(toWindow: newWindow)
        }

        fileprivate func stopObserving() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            gesture = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.observe(event)
                return event
            }
        }

        private func observe(_ event: NSEvent) {
            guard let window, event.window === window, event.momentumPhase.isEmpty else { return }
            guard window.isKeyWindow, window.attachedSheet == nil, let model else {
                gesture = nil
                return
            }

            switch event.phase {
            case .began:
                gesture = nil
                guard NSEvent.isSwipeTrackingFromScrollEventsEnabled, event.hasPreciseScrollingDeltas,
                      model.canGoBack || model.canGoForward, !isHiddenOrHasHiddenAncestor,
                      visibleRect.contains(convert(event.locationInWindow, from: nil)) else { return }
                gesture = (model.currentDirectoryPath, DirectorySwipeGesture())
            case .changed, .ended: break
            case .cancelled:
                gesture = nil
                return
            default: return
            }

            guard gesture?.directory == model.currentDirectoryPath else {
                gesture = nil
                return
            }
            gesture?.movement.add(horizontal: event.scrollingDeltaX, vertical: event.scrollingDeltaY,
                                  naturalScrolling: event.isDirectionInvertedFromDevice)
            if event.phase == .ended {
                let direction = gesture?.movement.direction
                gesture = nil
                switch direction {
                case .back: model.goBack()
                case .forward: model.goForward()
                case nil: break
                }
            }
        }
    }
}
