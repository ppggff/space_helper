import SwiftUI

enum FileListLayout {
    static let containerInset: CGFloat = 12
    static let cellInset: CGFloat = 10
    static let columnSpacing: CGFloat = 6
    static let iconWidth: CGFloat = 16
    static let searchLocationWidth: CGFloat = 52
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
    var width: CGFloat? = nil
    var ascendingFirst = false
    let identifier: String

    var body: some View {
        let active = sort.field == field
        let title = language.text(label) + (active ? (sort.ascending ? " ↑" : " ↓") : "")
        Button { sort.select(field, ascendingFirst: ascendingFirst) } label: {
            Group {
                if let width {
                    FileListCell(value: title, width: width, tint: active ? .primary : .secondary)
                } else {
                    Text(title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

struct FileListTable<Title: View, Columns: View, Rows: View>: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.displayScale) private var displayScale
    @ViewBuilder var title: Title
    @ViewBuilder var columns: Columns
    @ViewBuilder var rows: Rows

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        VStack(spacing: 0) {
            HStack(spacing: zoom.points(FileListLayout.columnSpacing)) {
                title.padding(.leading, zoom.points(FileListLayout.iconWidth + FileListLayout.columnSpacing))
                columns
            }
            .font(zoom.formDetail)
            .foregroundStyle(.secondary)
            .padding(.horizontal, zoom.points(FileListLayout.cellInset))
            .frame(height: zoom.points(26))
            .background(.primary.opacity(0.06))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) { rows }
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
