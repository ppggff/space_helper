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
                VStack(alignment: .leading, spacing: zoom.points(10)) {
                    Text(language.text("自定义门槛（MB）")).font(zoom.formTitle)
                    TextField(language.text("自定义门槛（MB）"), text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .accessibilityIdentifier(purpose == .spaceMap ? "space-map-custom-minimum" : "rapid-change-custom-minimum")
                        .onSubmit { apply() }
                    if validMinimum == nil {
                        Text(language.text("请输入 0 至 1,000,000,000 之间的整数。"))
                            .font(zoom.formDetail).foregroundStyle(.secondary)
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
                .frame(width: zoom.points(188))
                .padding(zoom.points(12))
                .scaleAppSheet()
                .onAppear { focused = true }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
        .help(language.text(purpose == .spaceMap
            ? "按文件或文件夹的已分配空间筛选。总占用和占比仍按完整数据计算。"
            : "只沿净变化符合方向和门槛的分支深入，显示每条分支最深的达标目录。输入 0 仍会跳过增减抵消的分支。"))
    }

    private func apply() {
        guard let value = validMinimum else { return }
        minimumMB = value
        editing = false
    }
}
