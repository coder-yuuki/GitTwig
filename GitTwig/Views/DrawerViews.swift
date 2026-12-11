import SwiftUI

/// The one bottom drawer: changed files, commit details or a full error message.
struct DrawerView: View {
    @ObservedObject var viewModel: AppViewModel
    var content: DrawerContent
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Label(title, systemImage: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if canExpand {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) { isExpanded.toggle() }
                    } label: {
                        Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.borderless)
                    .help(isExpanded ? "Shrink" : "Expand")
                }
                Button {
                    viewModel.drawer = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Close (Esc)")
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            Divider()

            switch content {
            case .changes:
                ChangedFilesList(files: viewModel.currentSnapshot?.changedFiles ?? []) {
                    viewModel.copyToPasteboard($0, label: "path")
                }
            case let .commit(row):
                CommitDetailContent(row: row, detail: viewModel.commitDetail, error: viewModel.commitDetailError) {
                    viewModel.copyToPasteboard($0, label: $1)
                }
            case let .error(_, message):
                ErrorDetailContent(message: message) { viewModel.copyToPasteboard(message, label: "error") }
            }
        }
        .frame(height: Self.height(for: content, isExpanded: isExpanded))
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
        .shadow(color: .black.opacity(0.18), radius: 10, y: -2)
    }

    private var canExpand: Bool {
        if case .commit = content { return true }
        return false
    }

    static func height(for content: DrawerContent, isExpanded: Bool) -> CGFloat {
        switch content {
        case .changes: return 240
        case .commit: return isExpanded ? 520 : 300
        case .error: return 220
        }
    }

    private var title: String {
        switch content {
        case .changes:
            let count = viewModel.currentSnapshot?.changedFiles.count ?? 0
            return "\(count) changed file\(count == 1 ? "" : "s")"
        case let .commit(row): return row.isCheckpoint ? "Checkpoint \(row.shortHash)" : "Commit \(row.shortHash)"
        case let .error(title, _): return title
        }
    }

    private var icon: String {
        switch content {
        case .changes: return "doc.badge.ellipsis"
        case let .commit(row): return row.isCheckpoint ? "diamond" : "smallcircle.filled.circle"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch content {
        case .changes: return TwigTheme.amber
        case let .commit(row): return row.isCheckpoint ? TwigTheme.bark : TwigTheme.leaf
        case .error: return TwigTheme.danger
        }
    }
}

extension ChangedFile.Kind {
    var color: Color {
        switch self {
        case .staged: return TwigTheme.leaf
        case .modified: return TwigTheme.amber
        case .added: return TwigTheme.teal
        case .deleted: return TwigTheme.danger
        case .renamed: return TwigTheme.sky
        case .untracked: return TwigTheme.bark
        case .conflict: return TwigTheme.rose
        }
    }
}

private struct ChangedFilesList: View {
    var files: [ChangedFile]
    var onCopy: (String) -> Void

    var body: some View {
        if files.isEmpty {
            Text("Working tree clean")
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(files) { file in
                        HoverRow(help: "Click to copy \(file.path)") {
                            onCopy(file.path)
                        } content: {
                            Text(file.kind.rawValue)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(file.kind.color)
                                .frame(width: 66)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(file.kind.color.opacity(0.12)))
                                .help("Git status “\(file.status)”")
                            Text(file.path)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .contextMenu {
                            Button("Copy Relative Path") { onCopy(file.path) }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }
}

private struct CommitDetailContent: View {
    var row: GitGraphRow
    var detail: CommitDetail?
    var error: String?
    var onCopy: (_ text: String, _ label: String) -> Void

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                Text(detail?.subject ?? row.subject)
                    .font(.subheadline.weight(.semibold))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if let body = detail?.body, !body.isEmpty {
                    Text(body)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(row.fullHash)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button {
                            onCopy(row.fullHash, "full hash")
                        } label: {
                            Image(systemName: "doc.on.doc").font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy full hash")
                    }
                    Text(authorLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if let parents = detail?.parents, !parents.isEmpty {
                        Text("Parent\(parents.count == 1 ? "" : "s"): " + parents.map { String($0.prefix(7)) }.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                if let checkpoint = row.checkpoint {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(checkpoint.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(TwigTheme.bark)
                        ForEach(checkpoint.refNames, id: \.self) { ref in
                            Text(ref)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                let pills = DecorationPill.pills(for: row.decorations)
                if !pills.isEmpty {
                    GitDecorationFlowLayout(spacing: 6) {
                        ForEach(pills) { pill in
                            GitDecorationPill(pill: pill).help(pill.tooltip)
                        }
                    }
                }

                Divider()

                if let detail {
                    fileList(detail)
                } else if let error {
                    Text(error).font(.caption).foregroundStyle(TwigTheme.danger).textSelection(.enabled)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var authorLine: String {
        guard let detail else { return "\(row.authorName) · \(row.relativeDate)" }
        return "\(detail.authorName) <\(detail.authorEmail)> · \(detail.date) (\(detail.relativeDate))"
    }

    @ViewBuilder
    private func fileList(_ detail: CommitDetail) -> some View {
        HStack(spacing: 8) {
            Text("\(detail.files.count) file\(detail.files.count == 1 ? "" : "s") changed")
                .font(.caption.weight(.semibold))
            Text("+\(detail.totalAdded)").foregroundStyle(TwigTheme.leaf)
            Text("−\(detail.totalDeleted)").foregroundStyle(TwigTheme.danger)
        }
        .font(.caption.monospacedDigit())

        VStack(spacing: 0) {
            ForEach(detail.files) { file in
                HoverRow(help: "Click to copy \(file.path)") {
                    onCopy(file.path, "path")
                } content: {
                    Text(file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    if let added = file.added, let deleted = file.deleted {
                        Text("+\(added)").foregroundStyle(TwigTheme.leaf)
                        Text("−\(deleted)").foregroundStyle(TwigTheme.danger)
                    } else {
                        Text("binary").foregroundStyle(.secondary)
                    }
                }
                .font(.caption.monospacedDigit())
                .contextMenu {
                    Button("Copy Relative Path") { onCopy(file.path, "path") }
                }
            }
        }
        .padding(.horizontal, -12)
    }
}

private struct ErrorDetailContent: View {
    var message: String
    var onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.vertical) {
                Text(message)
                    .font(.caption.monospaced())
                    .foregroundStyle(TwigTheme.danger)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(action: onCopy) {
                Label("Copy", systemImage: "doc.on.doc")
            }
            .controlSize(.small)
        }
        .padding(12)
    }
}

/// A full-width clickable row with a hover highlight.
private struct HoverRow<Content: View>: View {
    var help: String
    var action: () -> Void
    @ViewBuilder var content: Content

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) { content }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isHovering ? Color.primary.opacity(0.06) : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

/// Floating result of a sync or copy. Errors stay until dismissed and offer the full text.
struct ToastView: View {
    var toast: ToastMessage
    var onDetails: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(tint)
            Text(toast.text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            if toast.isError {
                if toast.details != nil {
                    Button("Details", action: onDetails)
                        .controlSize(.small)
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .help("Dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }

    private var tint: Color { toast.isError ? TwigTheme.danger : TwigTheme.leaf }
}
