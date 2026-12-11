import SwiftUI

/// Shared geometry of the commit graph.
enum GraphMetrics {
    static let rowHeight: CGFloat = 44
    static let checkpointRowHeight: CGFloat = 28
    static let laneSpacing: CGFloat = 14
    static let lineWidth: CGFloat = 2
    static let nodeRadius: CGFloat = 4.5
    static let gutterInset: CGFloat = 13
    static let maxLanes = 8

    static func height(of row: GitGraphRow) -> CGFloat {
        row.isCheckpoint ? checkpointRowHeight : rowHeight
    }

    /// Width of the graph gutter; the checkpoint rail (if any) is one extra lane on the right.
    static func gutterWidth(laneCount: Int, hasRail: Bool) -> CGFloat {
        gutterInset * 2 + CGFloat(laneCount - 1 + (hasRail ? 1 : 0)) * laneSpacing
    }

    static func x(column: Int, laneCount: Int) -> CGFloat {
        let lane = column == GitGraphRow.checkpointRailColumn ? laneCount : min(max(column, 0), laneCount - 1)
        return gutterInset + CGFloat(lane) * laneSpacing
    }
}

struct GitGraphView: View {
    var snapshot: RepositorySnapshot?
    var isLoading: Bool
    var repository: Repository?
    var selectedHash: String?
    var hasPendingUpdate = false
    var onRefresh: () -> Void
    var onChooseAgain: (Repository) -> Void
    var onOpenInFinder: (Repository) -> Void
    var onRemove: (Repository) -> Void

    var hasMore = false
    var loadingMore = false
    var historyError: String?
    var onLoadMore: () -> Void = {}
    var onSelect: (GitGraphRow) -> Void = { _ in }
    var onCopy: (_ text: String, _ label: String) -> Void = { _, _ in }
    var onApplyUpdate: () -> Void = {}
    var onScrolledChange: (Bool) -> Void = { _ in }
    /// Extra scroll room so the last rows can clear an open drawer.
    var bottomInset: CGFloat = 0

    private enum HeadPosition { case visible, above, below }

    @State private var headPosition = HeadPosition.visible
    @State private var isScrolled = false
    /// Latest offset, kept out of view state so scrolling does not invalidate the body.
    @State private var scrollOffset = ScrollOffsetBox()

    private static let scrollSpace = "GitTwig.graph"

    var body: some View {
        ZStack(alignment: .topLeading) {
            TwigTheme.surface

            if let snapshot {
                if snapshot.errorMessage != nil {
                    repositoryErrorView(snapshot: snapshot)
                } else if snapshot.graphRows.isEmpty {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(snapshot.graphText)
                            if loadingMore || historyError != nil { historyFooter }
                        }
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                } else {
                    graph(for: snapshot)
                }
            } else if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("No repository selected.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .top) {
            if hasPendingUpdate {
                FloatingPill(text: "New updates — click to refresh", systemImage: "arrow.clockwise",
                             tint: TwigTheme.sky, action: onApplyUpdate)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.15), value: hasPendingUpdate)
    }

    private func graph(for snapshot: RepositorySnapshot) -> some View {
        let rows = snapshot.graphRows
        let edgesByRow = edgesByRow(for: snapshot)
        let laneCount = visibleLaneCount(for: snapshot)
        let hasRail = rows.contains(where: \.isCheckpoint)
        let headIndex = rows.firstIndex(where: \.isHead)
        let headTop = headIndex.map { rows[..<$0].reduce(CGFloat(0)) { $0 + GraphMetrics.height(of: $1) } }
        let headID = headIndex.map { rows[$0].id }

        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            GitGraphRowView(
                                row: row,
                                laneCount: laneCount,
                                hasRail: hasRail,
                                edges: edgesByRow[row.rowIndex] ?? [],
                                isSelected: row.fullHash == selectedHash,
                                onSelect: { onSelect(row) },
                                onCopy: onCopy
                            )
                            .equatable()
                        }
                        if hasMore || historyError != nil {
                            historyFooter
                                .id(rows.count)
                                .onAppear {
                                    if historyError == nil { onLoadMore() }
                                }
                        } else {
                            Text("End of history")
                                .font(.caption).foregroundStyle(.tertiary).padding(12)
                        }
                        Color.clear.frame(height: bottomInset)
                    }
                    .background(GeometryReader { content in
                        Color.clear.preference(
                            key: ScrollOffsetKey.self,
                            value: -content.frame(in: .named(Self.scrollSpace)).minY
                        )
                    })
                }
                .coordinateSpace(name: Self.scrollSpace)
                .onPreferenceChange(ScrollOffsetKey.self) { offset in
                    scrollOffset.value = offset
                    updateScrollState(offset: offset, viewportHeight: viewport.size.height, headTop: headTop)
                }
                // The preference stays silent until the first scroll, and HEAD can start below the fold
                // (many checkpoints above it) or move when pages load or a drawer opens.
                .onAppear {
                    updateScrollState(offset: scrollOffset.value, viewportHeight: viewport.size.height, headTop: headTop)
                }
                .onChange(of: [headTop ?? -1, viewport.size.height, bottomInset]) { _ in
                    updateScrollState(offset: scrollOffset.value, viewportHeight: viewport.size.height, headTop: headTop)
                }
                .overlay(alignment: .bottomTrailing) {
                    if let headID, headPosition != .visible {
                        FloatingPill(
                            text: "HEAD",
                            systemImage: headPosition == .above ? "arrow.up" : "arrow.down",
                            tint: TwigTheme.leaf
                        ) {
                            withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(headID, anchor: .center) }
                        }
                        .help("Jump to HEAD")
                        .padding(12)
                        .padding(.bottom, bottomInset)
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.15), value: headPosition)
            }
        }
    }

    /// State only changes when a threshold is crossed, so scrolling does not re-render the list.
    private func updateScrollState(offset: CGFloat, viewportHeight: CGFloat, headTop: CGFloat?) {
        let scrolled = offset > 8
        if scrolled != isScrolled {
            isScrolled = scrolled
            onScrolledChange(scrolled)
        }
        var position = HeadPosition.visible
        if let headTop {
            if headTop + GraphMetrics.rowHeight <= offset {
                position = .above
            } else if headTop >= offset + viewportHeight - bottomInset {
                position = .below
            }
        }
        if position != headPosition { headPosition = position }
    }

    private var historyFooter: some View {
        VStack(spacing: 8) {
            if let historyError {
                Text(historyError).font(.caption).foregroundStyle(TwigTheme.danger).textSelection(.enabled)
                Button("Retry", action: onLoadMore)
            } else if loadingMore {
                ProgressView().controlSize(.small)
            } else {
                Button("Load more commits", action: onLoadMore)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(12)
    }

    private func repositoryErrorView(snapshot: RepositorySnapshot) -> some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                Text(snapshot.graphText)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(TwigTheme.danger)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let repository {
                    HStack(spacing: 8) {
                        Button {
                            onRefresh()
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }

                        Button {
                            onChooseAgain(repository)
                        } label: {
                            Label("Choose Again", systemImage: "folder")
                        }

                        Button {
                            onOpenInFinder(repository)
                        } label: {
                            Label("Finder", systemImage: "finder")
                        }

                        Spacer()

                        Button(role: .destructive) {
                            onRemove(repository)
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    private func visibleLaneCount(for snapshot: RepositorySnapshot) -> Int {
        let rowMax = snapshot.graphRows.map(\.column).max() ?? 0
        let edgeMax = snapshot.graphEdges.flatMap { [$0.fromColumn, $0.toColumn] }.max() ?? 0
        return min(max(max(rowMax, edgeMax) + 1, 1), GraphMetrics.maxLanes)
    }

    private func edgesByRow(for snapshot: RepositorySnapshot) -> [Int: [GitGraphEdge]] {
        var result: [Int: [GitGraphEdge]] = [:]
        for edge in snapshot.graphEdges where edge.toRow >= edge.fromRow {
            for rowIndex in edge.fromRow...edge.toRow {
                result[rowIndex, default: []].append(edge)
            }
        }
        return result
    }
}

private final class ScrollOffsetBox {
    var value: CGFloat = 0
}

private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Small floating action used for "jump to HEAD" and "updates available".
struct FloatingPill: View {
    var text: String
    var systemImage: String
    var tint: Color
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(text, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(.regularMaterial))
                .overlay(Capsule().stroke(tint.opacity(0.35), lineWidth: 1))
                .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
    }
}

private struct GitGraphRowView: View, Equatable {
    var row: GitGraphRow
    var laneCount: Int
    var hasRail: Bool
    var edges: [GitGraphEdge]
    var isSelected: Bool
    var onSelect: () -> Void
    var onCopy: (_ text: String, _ label: String) -> Void

    @State private var isHovering = false

    private static let visiblePillLimit = 2

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.laneCount == rhs.laneCount && lhs.hasRail == rhs.hasRail
            && lhs.edges == rhs.edges && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if let checkpoint = row.checkpoint {
                Text(checkpoint.label)
                    .font(.caption)
                    .foregroundStyle(TwigTheme.bark)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .opacity(0.6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                commitText
            }

            if isHovering {
                Button {
                    onCopy(row.shortHash, "short hash")
                } label: {
                    Image(systemName: "doc.on.doc").font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Copy short hash \(row.shortHash)")
            }

            Text(row.relativeDate.gitTwigShortRelativeDate)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .opacity(row.isCheckpoint ? 0.6 : 1)
                .frame(width: 34, alignment: .trailing)
        }
        .padding(.leading, GraphMetrics.gutterWidth(laneCount: laneCount, hasRail: hasRail) + 4)
        .padding(.trailing, 10)
        .frame(height: GraphMetrics.height(of: row))
        .background(isSelected ? TwigTheme.leaf.opacity(0.14) : (isHovering ? Color.primary.opacity(0.05) : Color.clear))
        .overlay(alignment: .leading) {
            GitGraphLinesView(row: row, laneCount: laneCount, edges: edges)
                .frame(width: GraphMetrics.gutterWidth(laneCount: laneCount, hasRail: hasRail))
                .allowsHitTesting(false)
        }
        .overlay(alignment: .leading) {
            // "You are here": a leaf bar that survives selection and hover backgrounds.
            if row.isHead { TwigTheme.leaf.frame(width: 2) }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Copy Short Hash") { onCopy(row.shortHash, "short hash") }
            Button("Copy Full Hash") { onCopy(row.fullHash, "full hash") }
            Button("Copy Message") { onCopy(row.subject, "message") }
        }
        .help(tooltip)
    }

    private var commitText: some View {
        let pills = DecorationPill.pills(for: row.decorations)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                ForEach(pills.prefix(Self.visiblePillLimit)) { pill in
                    GitDecorationPill(pill: pill)
                        .frame(maxWidth: 132, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(pill.tooltip)
                }
                if pills.count > Self.visiblePillLimit {
                    Text("+\(pills.count - Self.visiblePillLimit)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                        .fixedSize()
                        .help(pills.dropFirst(Self.visiblePillLimit).map(\.tooltip).joined(separator: "\n"))
                }
                Text(row.subject)
                    .font(.subheadline.weight(row.isHead ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text("\(row.shortHash) · \(row.authorName)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tooltip: String {
        if let checkpoint = row.checkpoint {
            return ([checkpoint.label] + checkpoint.refNames + ["\(row.shortHash) · \(row.relativeDate)"])
                .joined(separator: "\n")
        }
        return "\(row.shortHash) \(row.subject)\n\(row.authorName) · \(row.relativeDate)"
    }
}

/// Wrap labels without nested scroll views or hidden branch names.
struct GitDecorationFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width ?? 400, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrangement(width: bounds.width, subviews: subviews)
        for (index, point) in layout.positions.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: layout.sizes[index].width, height: layout.sizes[index].height)
            )
        }
    }

    private func arrangement(width: CGFloat, subviews: Subviews) -> (size: CGSize, positions: [CGPoint], sizes: [CGSize]) {
        let width = max(1, width)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var positions: [CGPoint] = []
        var sizes: [CGSize] = []
        for view in subviews {
            let ideal = view.sizeThatFits(.unspecified)
            let size = view.sizeThatFits(ProposedViewSize(width: min(ideal.width, width), height: nil))
            if x > 0 && x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            sizes.append(size)
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return (CGSize(width: width, height: y + lineHeight), positions, sizes)
    }
}

private struct GitGraphLinesView: View {
    var row: GitGraphRow
    var laneCount: Int
    var edges: [GitGraphEdge]

    var body: some View {
        Canvas { context, size in
            let midY = size.height / 2
            drawEdges(in: &context, size: size, midY: midY)
            drawNode(in: &context, midY: midY)
        }
    }

    private func drawEdges(in context: inout GraphicsContext, size: CGSize, midY: CGFloat) {
        // Many checkpoints share the one rail; identical segments are drawn once so dashes stay dashes.
        var drawnRailSegments: Set<String> = []
        for edge in edges {
            let fromX = xPosition(for: edge.fromColumn)
            let toX = xPosition(for: edge.toColumn)
            var path = Path()

            if edge.isCheckpoint {
                let part = edge.fromRow == row.rowIndex ? "from" : (edge.toRow == row.rowIndex ? "to" : "through")
                guard drawnRailSegments.insert("\(part):\(edge.edgeType):\(toX)").inserted else { continue }
            }

            if edge.fromRow == row.rowIndex {
                path.move(to: CGPoint(x: fromX, y: midY))
                switch edge.edgeType {
                case .linear, .branch:
                    path.addLine(to: CGPoint(x: fromX, y: size.height))
                case .merge:
                    path.addCurve(
                        to: CGPoint(x: toX, y: size.height),
                        control1: CGPoint(x: fromX, y: size.height),
                        control2: CGPoint(x: toX, y: midY)
                    )
                }
            } else if edge.toRow == row.rowIndex {
                switch edge.edgeType {
                case .linear, .merge:
                    path.move(to: CGPoint(x: toX, y: 0))
                    path.addLine(to: CGPoint(x: toX, y: midY))
                case .branch:
                    path.move(to: CGPoint(x: fromX, y: 0))
                    path.addCurve(
                        to: CGPoint(x: toX, y: midY),
                        control1: CGPoint(x: fromX, y: midY),
                        control2: CGPoint(x: toX, y: 0)
                    )
                }
            } else if row.rowIndex > edge.fromRow && row.rowIndex < edge.toRow {
                let x = edge.edgeType == .merge ? toX : fromX
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            } else {
                continue
            }

            if edge.isCheckpoint {
                context.stroke(
                    path, with: .color(TwigTheme.bark.opacity(0.6)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [3, 3])
                )
            } else {
                context.stroke(
                    path, with: .color(TwigTheme.lane(edge.colorIndex)),
                    style: StrokeStyle(lineWidth: GraphMetrics.lineWidth, lineCap: .round)
                )
            }
        }
    }

    private func drawNode(in context: inout GraphicsContext, midY: CGFloat) {
        let center = CGPoint(x: xPosition(for: row.column), y: midY)
        let surface = GraphicsContext.Shading.color(TwigTheme.surface)

        if row.isCheckpoint {
            // Hollow diamond: present, but clearly not part of real history.
            let r: CGFloat = 4.5
            var diamond = Path()
            diamond.move(to: CGPoint(x: center.x, y: center.y - r))
            diamond.addLine(to: CGPoint(x: center.x + r, y: center.y))
            diamond.addLine(to: CGPoint(x: center.x, y: center.y + r))
            diamond.addLine(to: CGPoint(x: center.x - r, y: center.y))
            diamond.closeSubpath()
            context.fill(diamond, with: surface)
            context.stroke(diamond, with: .color(TwigTheme.bark.opacity(0.6)), lineWidth: 1.5)
            return
        }

        let color = TwigTheme.lane(row.colorIndex)
        if row.isHead {
            // Double ring marks the current position.
            let outer = GraphMetrics.nodeRadius + 3.5
            context.fill(circle(at: center, radius: outer + 1), with: surface)
            context.stroke(circle(at: center, radius: outer), with: .color(color), lineWidth: 1.75)
            context.fill(circle(at: center, radius: GraphMetrics.nodeRadius - 0.5), with: .color(color))
        } else {
            let node = circle(at: center, radius: GraphMetrics.nodeRadius)
            context.fill(node, with: .color(color))
            context.stroke(node, with: surface, lineWidth: 1.5)
        }
    }

    private func circle(at center: CGPoint, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }

    private func xPosition(for column: Int) -> CGFloat {
        GraphMetrics.x(column: column, laneCount: laneCount)
    }
}

struct GitDecorationPill: View {
    var pill: DecorationPill

    var body: some View {
        HStack(spacing: 3) {
            Text(pill.text)
                .lineLimit(1)
                .truncationMode(.middle)
            if !pill.syncedRemotes.isEmpty {
                Image(systemName: "cloud.fill").font(.system(size: 8))
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundColor(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(color.opacity(isCurrent ? 0.20 : 0.10)))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(color.opacity(hasBorder ? 0.3 : 0), lineWidth: 1))
    }

    private var isCurrent: Bool { pill.isCurrentBranch || pill.kind == .head }

    private var hasBorder: Bool { pill.kind == .remoteBranch || pill.kind == .other }

    private var color: Color {
        if isCurrent { return TwigTheme.leaf }
        switch pill.kind {
        case .head: return TwigTheme.leaf
        case .localBranch: return TwigTheme.plum
        case .remoteBranch: return TwigTheme.sky
        case .tag: return TwigTheme.amber
        case .other: return .secondary
        }
    }
}

private extension String {
    var gitTwigShortRelativeDate: String {
        replacingOccurrences(of: " seconds ago", with: "s")
            .replacingOccurrences(of: " second ago", with: "s")
            .replacingOccurrences(of: " minutes ago", with: "m")
            .replacingOccurrences(of: " minute ago", with: "m")
            .replacingOccurrences(of: " hours ago", with: "h")
            .replacingOccurrences(of: " hour ago", with: "h")
            .replacingOccurrences(of: " days ago", with: "d")
            .replacingOccurrences(of: " day ago", with: "d")
            .replacingOccurrences(of: " weeks ago", with: "w")
            .replacingOccurrences(of: " week ago", with: "w")
            .replacingOccurrences(of: " months ago", with: "mo")
            .replacingOccurrences(of: " month ago", with: "mo")
            .replacingOccurrences(of: " years ago", with: "y")
            .replacingOccurrences(of: " year ago", with: "y")
            .replacingOccurrences(of: " ago", with: "")
    }
}
