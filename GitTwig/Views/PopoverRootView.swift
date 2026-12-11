import SwiftUI

struct PopoverRootView: View {
    @ObservedObject var viewModel: AppViewModel
    @State private var isShowingSwitcher = false
    @State private var isDrawerExpanded = false
    @FocusState private var isSearchFocused: Bool

    @State private var pendingAction: SyncAction?
    @State private var pendingTarget: SyncTarget?
    @State private var pendingRepository: Repository?

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.isShowingSettings {
                SettingsView(viewModel: viewModel)
            } else if viewModel.repositories.isEmpty {
                EmptyStateView(viewModel: viewModel)
            } else {
                mainContent
            }
        }
        .tint(TwigTheme.leaf)
        .background(TwigTheme.chrome)
        .onAppear { viewModel.popoverDidAppear() }
        .onDisappear { viewModel.popoverDidDisappear() }
        .confirmationDialog("Push to \(pendingTarget?.label ?? "")?", isPresented: Binding(
            get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }
        ), titleVisibility: .visible) {
            Button("Push") {
                if let target = pendingTarget, let repository = pendingRepository {
                    Task { await viewModel.synchronize(.push, target: target, repository: repository) }
                }
                pendingAction = nil
            }
            Button("Cancel", role: .cancel) { pendingAction = nil }
        } message: {
            Text("Send commits from \(pendingTarget?.branch ?? "") to its tracking branch.")
        }
    }

    // MARK: - Layout

    /// Three fixed bars, then the graph to the bottom edge. Everything transient floats above
    /// in this one ZStack — MenuBarExtra windows on macOS 13 do not host popovers/sheets reliably.
    private var mainContent: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                header
                Divider()
                syncStrip
                Divider()
                filterBar
                Divider()
                graph
            }

            VStack(spacing: 8) {
                Spacer(minLength: 0)
                if let toast = viewModel.toast {
                    ToastView(toast: toast, onDetails: viewModel.showToastDetails) { viewModel.toast = nil }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let drawer = viewModel.drawer {
                    DrawerView(viewModel: viewModel, content: drawer, isExpanded: $isDrawerExpanded)
                        .transition(.move(edge: .bottom))
                }
            }
            .padding(.bottom, viewModel.drawer == nil ? 12 : 0)
            .animation(.easeOut(duration: 0.18), value: viewModel.drawer)
            .animation(.easeOut(duration: 0.18), value: viewModel.toast)

            if isShowingSwitcher {
                // Transparent scrim: a click anywhere else dismisses the dropdown.
                Color.black.opacity(0.001)
                    .onTapGesture { isShowingSwitcher = false }
                RepositorySwitcherView(viewModel: viewModel) { isShowingSwitcher = false }
                    .padding(.top, TwigTheme.Bar.header - 2)
                    .padding(.leading, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
        }
        .background(shortcuts)
        .onChange(of: viewModel.historyQuery) { _ in viewModel.scheduleSearch() }
        .onChange(of: viewModel.historySearchField) { _ in
            if !viewModel.historyQuery.isEmpty { viewModel.scheduleSearch() }
        }
        .onChange(of: viewModel.drawer) { drawer in
            if drawer == nil { isDrawerExpanded = false }
        }
    }

    /// Window-wide shortcuts that have no visible button of their own.
    private var shortcuts: some View {
        ZStack {
            Button("Search") { beginSearch() }
                .keyboardShortcut("f")
            if isShowingSwitcher || viewModel.drawer != nil || viewModel.isSearching {
                Button("Close") { dismissTopmost() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func dismissTopmost() {
        if isShowingSwitcher {
            isShowingSwitcher = false
        } else if viewModel.drawer != nil {
            viewModel.drawer = nil
        } else if viewModel.isSearching {
            viewModel.closeSearch()
        }
    }

    private func beginSearch() {
        viewModel.isSearching = true
        // The field only exists after the bar swaps to search mode.
        DispatchQueue.main.async { isSearchFocused = true }
    }

    // MARK: - Header (44pt)

    private var header: some View {
        HStack(spacing: 8) {
            if let repository = viewModel.selectedRepository {
                Button {
                    withAnimation(.easeInOut(duration: 0.12)) { isShowingSwitcher.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        TwigAppIcon(size: 22)
                        Text(repository.displayName)
                            .font(.headline)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isShowingSwitcher ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Switch repository")
                .disabled(viewModel.syncAction != nil)
            }

            Spacer(minLength: 12)

            if viewModel.isLoading {
                ProgressView().controlSize(.small)
            }

            Button {
                Task { await viewModel.refreshSelectedRepository() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("r")
            .help("Refresh (⌘R) · \(lastUpdatedText)")
            .disabled(viewModel.isLoading)

            Button {
                viewModel.isShowingSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("Settings")
        }
        .padding(.horizontal, 12)
        .frame(height: TwigTheme.Bar.header)
    }

    // MARK: - Sync strip (36pt)

    private var syncStrip: some View {
        HStack(spacing: 8) {
            if let snapshot = viewModel.currentSnapshot {
                if let error = snapshot.errorMessage {
                    Label("Repository unavailable", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TwigTheme.danger)
                    Spacer(minLength: 8)
                    Button("Details") {
                        viewModel.drawer = .error(title: "Repository unavailable", message: error)
                    }
                    .controlSize(.small)
                } else {
                    branchSummary(snapshot)
                    workingTreeChip(snapshot)
                    Spacer(minLength: 8)
                    if viewModel.syncAction != nil {
                        ProgressView().controlSize(.small)
                    }
                    HStack(spacing: 6) {
                        syncButton(.pull, icon: "arrow.down", count: snapshot.behind)
                        syncButton(.push, icon: "arrow.up", count: snapshot.ahead)
                        syncButton(.fetch, icon: "arrow.triangle.2.circlepath", count: nil)
                    }
                    .controlSize(.small)
                    .disabled(viewModel.syncAction != nil || snapshot.upstream == nil || viewModel.isLoading)
                    .help(snapshot.upstream == nil
                          ? "No supported tracking branch. Configure one in your terminal."
                          : "Counts compare with locally stored remote information. Fetch to update.")
                }
            } else if let repository = viewModel.selectedRepository {
                Label(viewModel.summary(for: repository)?.branchName ?? "…", systemImage: "arrow.triangle.branch")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: TwigTheme.Bar.strip)
        .background(viewModel.currentSnapshot?.errorMessage == nil ? Color.clear : TwigTheme.danger.opacity(0.10))
    }

    private func branchSummary(_ snapshot: RepositorySnapshot) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(TwigTheme.leaf)
            Text(snapshot.branchName)
                .fontWeight(.semibold)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "arrow.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text(snapshot.upstream ?? "No upstream")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.caption.monospaced())
        .help("\(snapshot.branchName) → \(snapshot.upstream ?? "no upstream")")
    }

    @ViewBuilder
    private func workingTreeChip(_ snapshot: RepositorySnapshot) -> some View {
        if snapshot.isDirty {
            Button {
                viewModel.toggleChangesDrawer()
            } label: {
                HStack(spacing: 4) {
                    Circle().fill(TwigTheme.amber).frame(width: 6, height: 6)
                    Text("\(snapshot.changedFiles.count) change\(snapshot.changedFiles.count == 1 ? "" : "s")")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(TwigTheme.amber)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(TwigTheme.amber.opacity(viewModel.drawer == .changes ? 0.24 : 0.12)))
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help("Show changed files")
        } else {
            Label("Clean", systemImage: "checkmark")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize()
                .help("Working tree clean")
        }
    }

    @ViewBuilder
    private func syncButton(_ action: SyncAction, icon: String, count: Int?) -> some View {
        let hasWork = (count ?? 0) > 0
        let button = Button {
            startSync(action)
        } label: {
            Label(hasWork ? "\(count ?? 0) \(action.rawValue)" : action.rawValue, systemImage: icon)
                .labelStyle(.titleAndIcon)
                .fixedSize()
        }
        .disabled(action == .pull && viewModel.currentSnapshot?.isDirty == true)

        // Only buttons with pending commits ask for attention.
        if hasWork {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private func startSync(_ action: SyncAction) {
        Task {
            do {
                guard let repository = viewModel.selectedRepository else { return }
                let target = try await viewModel.syncTarget()
                if action == .push {
                    pendingTarget = target
                    pendingRepository = repository
                    pendingAction = action
                } else {
                    await viewModel.synchronize(action, target: target, repository: repository)
                }
            } catch {
                viewModel.showToast(ToastMessage(text: "\(action.rawValue) failed", isError: true,
                                                 details: error.localizedDescription))
            }
        }
    }

    // MARK: - Filter bar (36pt)

    private var filterBar: some View {
        HStack(spacing: 8) {
            if viewModel.isSearching {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search commit history", text: $viewModel.historyQuery)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                Picker("Search by", selection: $viewModel.historySearchField) {
                    ForEach(HistorySearchField.allCases, id: \.self) { field in
                        Text(field.rawValue).tag(field)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                Button {
                    viewModel.closeSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close search (Esc)")
            } else {
                Picker("Scope", selection: Binding(
                    get: { viewModel.historyScope }, set: { viewModel.setHistoryScope($0) }
                )) {
                    ForEach(HistoryScope.allCases, id: \.self) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help("All: every branch and tag · Current: HEAD and its upstream only")

                Text(commitCountText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if viewModel.checkpointCount > 0 {
                    checkpointChip
                }

                Button {
                    beginSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help("Search history (⌘F)")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: TwigTheme.Bar.strip)
    }

    private var checkpointChip: some View {
        let isOn = viewModel.showCheckpoints
        return Button {
            viewModel.setShowCheckpoints(!isOn)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "diamond.fill" : "diamond").font(.system(size: 8, weight: .semibold))
                Text("\(viewModel.checkpointCount)").font(.caption.weight(.medium).monospacedDigit())
            }
            .foregroundStyle(isOn ? TwigTheme.surface : TwigTheme.bark)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(isOn ? TwigTheme.bark : Color.clear))
            .overlay(Capsule().strokeBorder(
                TwigTheme.bark.opacity(isOn ? 0 : 0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 2])
            ))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(".", modifiers: [.command, .shift])
        .help("\(isOn ? "Hide" : "Show") \(viewModel.checkpointCount) AI checkpoint commit\(viewModel.checkpointCount == 1 ? "" : "s") (⇧⌘.)")
    }

    private var commitCountText: String {
        guard let snapshot = viewModel.currentSnapshot, snapshot.errorMessage == nil else { return "" }
        let count = snapshot.graphRows.count
        if count == 0 { return viewModel.historyLoading ? "Loading…" : "No commits" }
        return "\(count)\(viewModel.historyHasMore ? "+" : "") commit\(count == 1 ? "" : "s")"
    }

    // MARK: - Graph

    private var graph: some View {
        GitGraphView(
            snapshot: viewModel.currentSnapshot,
            isLoading: viewModel.isLoading,
            repository: viewModel.selectedRepository,
            selectedHash: viewModel.selectedCommitHash,
            hasPendingUpdate: viewModel.hasPendingUpdate,
            onRefresh: { Task { await viewModel.refreshSelectedRepository() } },
            onChooseAgain: { viewModel.chooseAgain(for: $0) },
            onOpenInFinder: { viewModel.openInFinder($0) },
            onRemove: { viewModel.removeRepository($0) },
            hasMore: viewModel.historyHasMore,
            loadingMore: viewModel.historyLoading,
            historyError: viewModel.historyError,
            onLoadMore: { Task { await viewModel.loadMoreHistory() } },
            onSelect: { viewModel.showCommit($0) },
            onCopy: { viewModel.copyToPasteboard($0, label: $1) },
            onApplyUpdate: { viewModel.applyPendingUpdate() },
            onScrolledChange: { viewModel.isGraphScrolled = $0 },
            bottomInset: viewModel.drawer.map { DrawerView.height(for: $0, isExpanded: isDrawerExpanded) } ?? 0
        )
        .id(viewModel.historyIdentity)
    }

    private var lastUpdatedText: String {
        guard let updatedAt = viewModel.currentSnapshot?.updatedAt else {
            return "Never updated"
        }
        return "Updated \(updatedAt.gitTwigRelativeText)"
    }
}
