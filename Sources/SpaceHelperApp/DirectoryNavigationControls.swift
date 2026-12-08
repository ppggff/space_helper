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

/// A background view scopes native horizontal swipe tracking to one dashboard panel.
struct DirectorySwipeRegion: NSViewRepresentable {
    let model: IndexViewModel

    func makeNSView(context: Context) -> Region { Region() }

    func updateNSView(_ view: Region, context: Context) { view.model = model }

    final class Region: NSView {
        weak var model: IndexViewModel?
        private var monitor: Any?
        private var tracking = false

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            tracking = false
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self else { return event }
                return self.track(event)
            }
        }

        private func track(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.isKeyWindow, window.attachedSheet == nil else { return event }
            guard !tracking, let model, NSEvent.isSwipeTrackingFromScrollEventsEnabled,
                  event.hasPreciseScrollingDeltas, event.phase == .began, event.momentumPhase.isEmpty,
                  !isHiddenOrHasHiddenAncestor, visibleRect.contains(convert(event.locationInWindow, from: nil)),
                  abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) * 1.5 else { return event }

            // Keep rightward finger motion as Back regardless of the scrolling direction preference.
            let back = (event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX) > 0
            guard back ? model.canGoBack : model.canGoForward else { return event }
            let path = model.currentDirectoryPath
            tracking = true
            event.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount], dampenAmountThresholdMin: -1, max: 1) {
                [weak self, weak model] amount, _, complete, _ in
                guard complete, let self else { return }
                self.tracking = false
                guard abs(amount) >= 0.99, let model, self.model === model, self.window != nil,
                      model.currentDirectoryPath == path else { return }
                if back { model.goBack() } else { model.goForward() }
            }
            return nil
        }
    }
}
