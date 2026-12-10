import SwiftUI

enum FileListLayout {
    static let containerInset: CGFloat = 12
    static let cellInset: CGFloat = 10
    static let columnSpacing: CGFloat = 6
    static let iconWidth: CGFloat = 16
    static let searchLocationWidth: CGFloat = 52
}

struct FileListTable<Columns: View, Rows: View>: View {
    @Environment(\.displayScale) private var displayScale
    let title: String
    @ViewBuilder var columns: Columns
    @ViewBuilder var rows: Rows

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        VStack(spacing: 0) {
            HStack(spacing: FileListLayout.columnSpacing) {
                Text(title)
                    .padding(.leading, FileListLayout.iconWidth + FileListLayout.columnSpacing)
                    .frame(maxWidth: .infinity, alignment: .leading)
                columns
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, FileListLayout.cellInset)
            .frame(height: 26)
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
    let title: String
    var count: String? = nil

    var body: some View {
        HStack {
            Text(title).font(.callout.weight(.semibold))
            Spacer(minLength: 6)
            if let count { Text(count).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

struct FileListRow<Columns: View>: View {
    let name: String
    var detail: String? = nil
    var symbol = "doc"
    @ViewBuilder var columns: Columns

    var body: some View {
        HStack(spacing: FileListLayout.columnSpacing) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: FileListLayout.iconWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.caption.weight(.medium))
                if let detail, !detail.isEmpty {
                    Text(detail).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            columns.font(.caption2)
        }
        .padding(.horizontal, FileListLayout.cellInset)
        .padding(.vertical, 4)
        .frame(minHeight: 27)
        .background(alignment: .bottom) { Divider().padding(.horizontal, FileListLayout.cellInset) }
        .contentShape(Rectangle())
    }
}

struct FileListCell: View {
    let value: String
    let width: CGFloat
    var tint: Color = .primary

    var body: some View {
        Text(value)
            .lineLimit(1)
            .truncationMode(.middle)
            .monospacedDigit()
            .foregroundStyle(tint)
            .frame(width: width, alignment: .trailing)
    }
}
