import AppKit
import SwiftUI

// Build one native menu per click. Window updates can change the button's
// position but never mutate the items AppKit is currently tracking.
@MainActor
final class SearchScopeButtonAnchor {
    private weak var view: NSView?

    struct Position: NSViewRepresentable {
        let anchor: SearchScopeButtonAnchor

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            anchor.view = view
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {
            anchor.view = view
        }
    }

    func show(for model: IndexViewModel, language: InterfaceLanguage) {
        guard let view, view.window != nil else { return }
        let menu = SearchScopeMenu(model: model, language: language)
        let edge = view.isFlipped ? view.bounds.maxY : view.bounds.minY
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: edge), in: view)
    }
}

@MainActor
final class SearchScopeMenu: NSMenu {
    private weak var model: IndexViewModel?

    init(model: IndexViewModel, language: InterfaceLanguage) {
        self.model = model
        super.init(title: language.text("搜索范围"))
        for scope in FileSearchScope.allCases {
            let item = addItem(withTitle: language.text(scope.label), action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: scope.symbol, accessibilityDescription: nil)
            item.state = scope == model.searchScope ? .on : .off
            item.representedObject = scope.rawValue
        }
    }

    required init(coder: NSCoder) { fatalError("Search scope menus are created on demand") }

    @objc private func choose(_ item: NSMenuItem) {
        guard let model, let value = item.representedObject as? String,
              let scope = FileSearchScope(rawValue: value), scope != model.searchScope else { return }
        model.searchScope = scope
    }
}

struct WindowSearchField: NSViewRepresentable {
    @Environment(\.interfaceLanguage) private var language
    @Binding var text: String
    let enabled: Bool
    let focusRequest: Int
    let submit: () -> Void
    let remember: (String) -> Void

    func makeNSView(context: Context) -> SearchField {
        let field = SearchField()
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.drawsBackground = false
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit)
        return field
    }

    func updateNSView(_ field: SearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
        field.isEnabled = enabled
        field.focusRequest = focusRequest
        let placeholder = language.text("搜索名称或路径")
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        field.toolTip = language.text("⌘F 或 / 展开搜索，Esc 收起。名称和目录可以用空格或 / 组合。")
        field.setAccessibilityLabel(placeholder)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: WindowSearchField
        private var editedQuery: String?

        init(parent: WindowSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            let query = field.stringValue
            editedQuery = query
            parent.text = query
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let editedQuery else { return }
            self.editedQuery = nil
            parent.remember(editedQuery)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText(),
                  let field = control as? NSTextField else { return false }
            submit(field)
            return true
        }

        @objc func submit(_ field: NSTextField) {
            guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            editedQuery = nil
            parent.text = field.stringValue
            parent.remember(field.stringValue)
            parent.submit()
        }
    }

    final class SearchField: NSTextField {
        var focusRequest = 0 { didSet { requestFocus() } }
        private var appliedFocusRequest = 0
        private var mouseMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
            guard window != nil else { return }
            requestFocus()
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                if let self, let window = self.window, event.window === window, self.currentEditor() != nil,
                   !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    window.makeFirstResponder(nil)
                }
                return event
            }
        }

        private func requestFocus() {
            guard window != nil, isEnabled, focusRequest != appliedFocusRequest else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isEnabled, self.focusRequest != self.appliedFocusRequest,
                      self.window?.makeFirstResponder(self) == true else { return }
                self.appliedFocusRequest = self.focusRequest
            }
        }

        deinit { if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) } }
    }
}
