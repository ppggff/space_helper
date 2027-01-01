import SwiftUI

enum MinimumMegabytes {
    static let range = 0...1_000_000_000

    static func parse(_ draft: String) -> Int? {
        guard let value = Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)),
              range.contains(value) else { return nil }
        return value
    }
}

struct MinimumSizePicker: View {
    enum Purpose { case spaceMap, rapidChanges }
    let purpose: Purpose
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    @Binding var minimumMB: Int
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool
    private var presets: [Int] {
        purpose == .spaceMap ? [0, 1, 10, 100] : RapidChangeThreshold.presets
    }

    private func label(_ value: Int) -> String {
        if value == 0 { return language.text("不限") }
        if purpose == .rapidChanges && value.isMultiple(of: 1_000) { return "\(value / 1_000) GB" }
        return "\(value) MB"
    }

    private var validMinimum: Int? { MinimumMegabytes.parse(draft) }

    var body: some View {
        HStack(spacing: zoom.points(5)) {
            ViewThatFits(in: .horizontal) {
                Text(language.text("门槛")).font(zoom.caption2).foregroundStyle(.secondary)
                Color.clear.frame(width: 0, height: 0)
            }
            Menu {
                ForEach(presets, id: \.self) { value in
                    Button { minimumMB = value } label: {
                        if value == minimumMB {
                            Label(label(value), systemImage: "checkmark")
                        } else {
                            Text(label(value))
                        }
                    }
                }
                Divider()
                Button(language.text("自定义")) {
                    draft = String(minimumMB)
                    editing = true
                }
            } label: {
                Text(label(minimumMB)).monospacedDigit()
            }
            .controlSize(zoom.smallControl)
            .fixedSize()
            .frame(minWidth: zoom.points(76), alignment: .trailing)
            .layoutPriority(1)
            .accessibilityLabel(language.text(purpose == .spaceMap ? "最小显示占用" : "净变化门槛"))
            .accessibilityValue(label(minimumMB))
            .accessibilityIdentifier(purpose == .spaceMap ? "space-map-minimum" : "rapid-change-threshold")
            .popover(isPresented: $editing) {
                VStack(alignment: .leading, spacing: zoom.points(8)) {
                    Text(language.text("自定义门槛（MB）")).font(zoom.formDetail.bold())
                    TextField(language.text("自定义门槛（MB）"), text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .accessibilityIdentifier(purpose == .spaceMap ? "space-map-custom-minimum" : "rapid-change-custom-minimum")
                        .onSubmit { apply() }
                    if validMinimum == nil {
                        Text(language.text("请输入 0 至 1,000,000,000 之间的整数。"))
                            .font(zoom.caption2).foregroundStyle(.secondary)
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Spacer()
                        Button(language.text("取消")) { editing = false }.keyboardShortcut(.cancelAction)
                        Button(language.text("完成")) { apply() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(validMinimum == nil)
                    }
                }
                .frame(width: zoom.points(168))
                .padding(zoom.points(10))
                .scalePanelPopover(zoom)
                .onAppear { focused = true }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
        .help(language.text(purpose == .spaceMap
            ? "按当前选择的占用统计筛选文件和目录。隐藏小项目不会改变总量和占比。"
            : "按目录净变化筛选。即使上层增减抵消，也会查找下层变化。输入 0 显示所有非零变化。"))
    }

    private func apply() {
        guard let value = validMinimum else { return }
        minimumMB = value
        editing = false
    }
}
