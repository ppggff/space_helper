import SwiftUI

struct FileListTable<Columns: View, Rows: View>: View {
    let title: String
    @ViewBuilder var columns: Columns
    @ViewBuilder var rows: Rows

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(title).frame(maxWidth: .infinity, alignment: .leading)
                columns
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .frame(height: 24)
            .background(.quaternary.opacity(0.12))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) { rows }
            }
        }
    }
}

struct FileListRow<Columns: View>: View {
    let name: String
    var detail: String? = nil
    var symbol = "doc"
    @ViewBuilder var columns: Columns

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 16)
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
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(minHeight: 27)
        .background(alignment: .bottom) { Divider() }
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
