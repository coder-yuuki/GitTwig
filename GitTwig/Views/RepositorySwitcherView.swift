import SwiftUI

/// Dropdown card under the header listing every repository.
struct RepositorySwitcherView: View {
    @ObservedObject var viewModel: AppViewModel
    var onClose: () -> Void

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(viewModel.repositories) { repository in
                    Button {
                        viewModel.selectRepository(repository)
                        onClose()
                    } label: {
                        RepositoryRowView(
                            repository: repository,
                            summary: viewModel.summary(for: repository),
                            isSelected: repository.id == viewModel.selectedRepositoryID
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
        .frame(width: 380)
        .frame(maxHeight: min(CGFloat(viewModel.repositories.count) * 44 + 8, 280))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
    }
}

private struct RepositoryRowView: View {
    var repository: Repository
    var summary: RepositorySummary?
    var isSelected: Bool

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark")
                .font(.caption.weight(.bold))
                .foregroundStyle(TwigTheme.leaf)
                .opacity(isSelected ? 1 : 0)
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 2) {
                Text(repository.displayName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(repository.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Text(summary?.branchName ?? "...")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: 110, alignment: .trailing)

            Text(summary?.statusText ?? "")
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(summary?.errorMessage == nil ? Color.primary : TwigTheme.danger)
                .frame(width: 40, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .contentShape(Rectangle())
        .background(isSelected ? TwigTheme.leaf.opacity(0.12) : (isHovering ? Color.primary.opacity(0.06) : Color.clear))
        .onHover { isHovering = $0 }
    }
}
