import SwiftUI

enum FileListLayout {
    static let containerInset: CGFloat = 12
    static let cellInset: CGFloat = 10
    static let columnSpacing: CGFloat = 6
    static let iconWidth: CGFloat = 16
    static let searchLocationWidth: CGFloat = 52
}

struct FileColumn {
    let id: String
    let width: CGFloat

    init(_ id: String, _ width: CGFloat) {
        self.id = id
        self.width = width
    }
}

struct FileColumnWidths: Equatable {
    fileprivate var values = [String: CGFloat]()

    func width(_ id: String, fallback: CGFloat) -> CGFloat { values[id] ?? fallback }

    static func fit(_ columns: [FileColumn], preferences: [String: CGFloat], available: CGFloat) -> Self {
        let preferred = columns.map { max(28, min(480, preferences[$0.id] ?? $0.width)) }
        let total = preferred.reduce(0, +)
        let minimum = CGFloat(columns.count) * 28
        let widths: [CGFloat]
        if total <= available { widths = preferred }
        else if available <= minimum {
            widths = Array(repeating: available / CGFloat(max(1, columns.count)), count: columns.count)
        } else {
            let scale = (available - minimum) / (total - minimum)
            widths = preferred.map { 28 + ($0 - 28) * scale }
        }
        return Self(values: Dictionary(uniqueKeysWithValues: zip(columns.map(\.id), widths)))
    }

    static func verify() throws {
        let columns = [FileColumn("allocated", 72), FileColumn("change", 68)]
        let preferred: [String: CGFloat] = ["allocated": 140]
        let normal = fit(columns, preferences: preferred, available: 300)
        let narrow = fit(columns, preferences: preferred, available: 100)
        let compact = fit(columns, preferences: preferred, available: 40)
        guard normal.values == ["allocated": 140, "change": 68],
              narrow.values.values.allSatisfy({ $0 >= 28 }),
              abs(narrow.values.values.reduce(0, +) - 100) < 0.01,
              compact.values == ["allocated": 20, "change": 20]
        else { throw SelfTest.Failure("Invalid resizable table column layout") }
        print("FILE_COLUMN_WIDTHS PASS (saved widths, narrow panels and minimums)")
    }
}

struct FileColumnLayout {
    let widths: FileColumnWidths
    fileprivate let resize: (String, CGFloat, Bool) -> Void

    func width(_ column: FileColumn) -> CGFloat { widths.width(column.id, fallback: column.width) }

    func handle(_ column: FileColumn, edge: HorizontalEdge = .leading, spansRows: Bool = false) -> some View {
        FileColumnHandle(id: column.id, width: width(column), edge: edge, spansRows: spansRows) { width, commit in
            resize(column.id, width, commit)
        }
    }

    func heading<Label: View>(_ column: FileColumn, zoom: InterfaceScale, resizable: Bool = true,
                              @ViewBuilder label: () -> Label) -> some View {
        label()
            .lineLimit(1)
            .frame(width: zoom.points(width(column)), alignment: .trailing)
            .overlay(alignment: .leading) {
                if resizable { handle(column) }
            }
    }

    func resizeRegion(_ column: FileColumn, zoom: InterfaceScale, edge: HorizontalEdge = .leading) -> some View {
        Color.clear
            .allowsHitTesting(false)
            .frame(width: zoom.points(width(column)))
            .overlay(alignment: edge == .leading ? .leading : .trailing) {
                handle(column, edge: edge, spansRows: true)
            }
    }
}

/// Fixed-width columns take space from a flexible label or bar, keeping the
/// panel's original scroll and swipe behavior.
struct FileColumnSizing<Content: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @AppStorage private var stored: Data
    @State private var preview: [String: CGFloat]?
    let columns: [FileColumn]
    let reserved: CGFloat
    let content: (FileColumnLayout) -> Content

    init(_ table: String, columns: [FileColumn], reserved: CGFloat, @ViewBuilder content: @escaping (FileColumnLayout) -> Content) {
        _stored = AppStorage(wrappedValue: Data(), "fileColumnWidths." + table)
        self.columns = columns
        self.reserved = reserved
        self.content = content
    }

    var body: some View {
        GeometryReader { geometry in
            let available = max(0, geometry.size.width / zoom.points(1) - reserved - 68)
            let saved = (try? JSONDecoder().decode([String: CGFloat].self, from: stored)) ?? [:]
            let current = FileColumnWidths.fit(columns, preferences: preview ?? saved, available: available)
            content(FileColumnLayout(widths: current, resize: { id, proposed, commit in
                let rest = current.values.reduce(CGFloat.zero) { $0 + ($1.key == id ? 0 : $1.value) }
                let maximum = min(480, available - rest)
                var next = saved
                if maximum >= 28 { next[id] = min(maximum, max(28, proposed)) }
                if commit {
                    if next != saved, let data = try? JSONEncoder().encode(next) { stored = data }
                    preview = nil
                } else {
                    preview = next
                }
            }))
        }
        .onChange(of: columns.map(\.id)) { _, _ in preview = nil }
    }
}

private struct FileColumnHandle: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let id: String
    let width: CGFloat
    let edge: HorizontalEdge
    let spansRows: Bool
    let resize: (CGFloat, Bool) -> Void
    @State private var start: CGFloat?
    @State private var hovering = false

    private var dragDirection: CGFloat { edge == .leading ? -1 : 1 }

    var body: some View {
        Rectangle().fill(.clear)
            .overlay {
                Rectangle().fill(.secondary.opacity(hovering || start != nil ? 0.65 : 0))
                    .frame(width: 1)
                    .padding(.vertical, zoom.points(spansRows ? 0 : 5))
                    .allowsHitTesting(false)
            }
            .frame(width: zoom.points(9), height: spansRows ? nil : zoom.points(22))
            .contentShape(Rectangle())
            .offset(x: dragDirection * zoom.points(4.5))
            .onHover {
                hovering = $0
                ($0 ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if start == nil { start = width }
                    resize((start ?? width) + dragDirection * value.translation.width / zoom.points(1), false)
                }
                .onEnded { value in
                    resize((start ?? width) + dragDirection * value.translation.width / zoom.points(1), true)
                    start = nil
                })
            .onDisappear {
                if hovering { NSCursor.arrow.set() }
            }
            .help(language.text("拖动调整列宽"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(language.text("调整列宽"))
            .accessibilityIdentifier("resize-column-" + id)
            .accessibilityAdjustableAction { action in
                switch action {
                case .increment: resize(width + 12, true)
                case .decrement: resize(width - 12, true)
                @unknown default: break
                }
            }
    }
}

struct FileListSort<Field: Equatable>: Equatable {
    var field: Field
    var ascending = true

    mutating func select(_ next: Field, ascendingFirst: Bool) {
        ascending = next == field ? !ascending : ascendingFirst
        field = next
    }

    // Missing measurements stay below real values in both directions.
    func precedes<Value: Comparable>(_ a: Value?, _ b: Value?, tie: @autoclosure () -> Bool) -> Bool {
        guard a != b else { return tie() }
        guard let a, let b else { return a != nil }
        return ascending ? a < b : a > b
    }

    func namePrecedes(_ a: String, _ b: String, tie: @autoclosure () -> Bool) -> Bool {
        let result = a.localizedStandardCompare(b)
        return result == .orderedSame ? tie() : result == (ascending ? .orderedAscending : .orderedDescending)
    }
}

struct FileListHeading<Field: Equatable>: View {
    @Environment(\.interfaceLanguage) private var language
    let label: String.LocalizationValue
    let field: Field
    @Binding var sort: FileListSort<Field>
    var ascendingFirst = false
    let identifier: String
    var resize: (FileColumnLayout, FileColumn)? = nil

    var body: some View {
        let active = sort.field == field
        let title = language.text(label) + (active ? (sort.ascending ? " ↑" : " ↓") : "")
        Button { sort.select(field, ascendingFirst: ascendingFirst) } label: {
            Group {
                if let (layout, column) = resize {
                    FileListCell(value: title, width: layout.width(column), tint: active ? .primary : .secondary)
                } else {
                    Text(title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .overlay(alignment: .leading) {
            if let (layout, column) = resize { layout.handle(column) }
        }
    }
}

struct FileListTable<Title: View, Columns: View, Rows: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.displayScale) private var displayScale
    let id: String
    let sizes: [FileColumn]
    @ViewBuilder var title: Title
    @ViewBuilder var columns: (FileColumnLayout) -> Columns
    @ViewBuilder var rows: (FileColumnLayout) -> Rows

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        let reserved = FileListLayout.cellInset * 2 + FileListLayout.iconWidth
            + CGFloat(sizes.count + 1) * FileListLayout.columnSpacing
        FileColumnSizing(id, columns: sizes, reserved: reserved) { layout in
            VStack(spacing: 0) {
                HStack(spacing: zoom.points(FileListLayout.columnSpacing)) {
                    title.padding(.leading, zoom.points(FileListLayout.iconWidth + FileListLayout.columnSpacing))
                    columns(layout)
                }
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
                .padding(.horizontal, zoom.points(FileListLayout.cellInset))
                .frame(height: zoom.points(26))
                .background(.primary.opacity(0.06))
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) { rows(layout) }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.primary.opacity(0.14), lineWidth: 1 / displayScale)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct FileListSectionHeading: View {
    @Environment(\.interfaceScale) private var zoom
    let title: String
    var count: String? = nil

    var body: some View {
        HStack {
            Text(title).font(zoom.formBody.weight(.semibold))
            Spacer(minLength: zoom.points(6))
            if let count { Text(count).font(zoom.formDetail).foregroundStyle(.secondary) }
        }
    }
}

struct FileListRow<Columns: View>: View {
    @Environment(\.interfaceScale) private var zoom
    let name: String
    var detail: String? = nil
    var symbol = "doc"
    @ViewBuilder var columns: Columns

    var body: some View {
        HStack(spacing: zoom.points(FileListLayout.columnSpacing)) {
            Image(systemName: symbol)
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
                .frame(width: zoom.points(FileListLayout.iconWidth))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: zoom.points(2)) {
                Text(name).font(zoom.formDetail.weight(.medium))
                if let detail, !detail.isEmpty {
                    Text(detail).font(zoom.formDetail).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            columns.font(zoom.formDetail)
        }
        .padding(.horizontal, zoom.points(FileListLayout.cellInset))
        .padding(.vertical, zoom.points(4))
        .frame(minHeight: zoom.points(27))
        .background(alignment: .bottom) { Divider().padding(.horizontal, zoom.points(FileListLayout.cellInset)) }
        .contentShape(Rectangle())
    }
}

struct FileListCell: View {
    @Environment(\.interfaceScale) private var zoom
    let value: String
    let width: CGFloat
    var tint: Color = .primary

    var body: some View {
        Text(value)
            .lineLimit(1)
            .truncationMode(.middle)
            .monospacedDigit()
            .foregroundStyle(tint)
            .frame(width: zoom.points(width), alignment: .trailing)
    }
}
