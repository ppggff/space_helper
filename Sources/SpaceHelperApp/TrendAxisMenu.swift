import SwiftUI

struct TrendChartControlLabel: View {
    @Environment(\.interfaceScale) private var zoom
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: zoom.points(10), weight: .medium))
            .foregroundStyle(.secondary)
            .offset(x: zoom.points(1))
            .frame(width: zoom.points(24), height: zoom.points(TrendTimeAxis.rowHeight), alignment: .trailing)
            .contentShape(Rectangle())
    }
}

struct TrendChartControlStyle: ViewModifier {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false
    var active = false

    func body(content: Content) -> some View {
        content
            .buttonStyle(.plain)
            .controlSize(zoom.smallControl)
            .fixedSize()
            .opacity(hovering || active || contrast == .increased ? 1 : 0.5)
            .onHover { hovering = $0 }
    }
}

enum TrendAxisRange {
    case folder, disk

    var standard: Int { self == .folder ? 100 : 1_000 }
    var presets: [Int] {
        self == .folder ? [10, 100, 500, 1_000, 5_000] : [500, 1_000, 5_000, 10_000, 50_000]
    }

    func validated(_ saved: Int?) -> Int {
        guard let saved, MinimumMegabytes.range.contains(saved) else { return standard }
        return saved
    }

    func label(_ mb: Int, language: InterfaceLanguage) -> String {
        if mb == 0 { return language.text("自动") }
        let size = mb.isMultiple(of: 1_000) ? "\(mb / 1_000) GB" : "\(mb) MB"
        return self == .folder ? "±" + size : size
    }
}

struct TrendAxisMenu: View {
    @Environment(\.interfaceLanguage) private var language
    let kind: TrendAxisRange
    @Binding var initialMB: Int
    @State private var editing = false

    private var title: String {
        language.text(kind == .folder ? "目录纵轴初始范围" : "磁盘纵轴初始跨度")
    }

    private var choices: [Int] {
        var options = [0] + kind.presets
        if !options.contains(initialMB) { options.append(initialMB) }
        return options.sorted()
    }

    var body: some View {
        Menu {
            Picker(title, selection: $initialMB) {
                ForEach(choices, id: \.self) { value in
                    Text(verbatim: kind.label(value, language: language)).tag(value)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button(language.text("自定义")) {
                editing = true
            }
        } label: {
            TrendChartControlLabel(symbol: "slider.horizontal.3")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .modifier(TrendChartControlStyle(active: editing))
        .accessibilityIdentifier("trend-axis-range")
        .accessibilityLabel(title)
        .accessibilityValue(kind.label(initialMB, language: language))
        .help(title + " · " + kind.label(initialMB, language: language))
        .popover(isPresented: $editing) {
            TrendAxisEditor(kind: kind, title: title, initialMB: $initialMB)
        }
    }
}

private struct TrendAxisEditor: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.dismiss) private var dismiss
    let kind: TrendAxisRange
    let title: String
    @Binding var initialMB: Int
    @State private var draft: String
    @FocusState private var focused: Bool

    init(kind: TrendAxisRange, title: String, initialMB: Binding<Int>) {
        self.kind = kind
        self.title = title
        _initialMB = initialMB
        _draft = State(initialValue: String(initialMB.wrappedValue == 0 ? kind.standard : initialMB.wrappedValue))
    }

    private var customMB: Int? {
        guard let number = MinimumMegabytes.parse(draft), number > 0 else { return nil }
        return number
    }

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            Text(title).font(zoom.formDetail.bold())
            HStack {
                if kind == .folder { Text("±") }
                TextField(title, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .accessibilityIdentifier("trend-axis-custom-mb")
                    .onSubmit { apply() }
                Text("MB")
            }
            Text(language.text(customMB == nil ? "请输入 1 至 1,000,000,000 之间的整数。"
                               : "超出范围时自动扩大，回落后最多收窄至初始范围。"))
                .font(zoom.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(language.text("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.text("完成")) { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(customMB == nil)
            }
        }
        .frame(width: zoom.points(200))
        .padding(zoom.points(10))
        .scalePanelPopover(zoom)
        .onAppear { focused = true }
    }

    private func apply() {
        guard let customMB else { return }
        initialMB = customMB
        dismiss()
    }
}
