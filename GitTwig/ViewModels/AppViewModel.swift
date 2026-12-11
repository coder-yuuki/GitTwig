import AppKit
import Foundation
import SwiftUI

/// The single bottom drawer slot; opening one replaces whatever was there.
enum DrawerContent: Equatable {
    case changes
    case commit(GitGraphRow)
    case error(title: String, message: String)
}

struct ToastMessage: Identifiable, Equatable {
    var id = UUID()
    var text: String
    var isError = false
    /// Full error text, shown in the drawer via "Details".
    var details: String?
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var repositories: [Repository]
    @Published var selectedRepositoryID: UUID?
    @Published var currentSnapshot: RepositorySnapshot?
    @Published var summariesByRepositoryID: [UUID: RepositorySummary]
    @Published var isLoading: Bool
    @Published var errorMessage: String?
    @Published var isShowingSettings: Bool
    @Published var commitLimit: Int
    @Published private(set) var showCheckpoints: Bool
    @Published private(set) var historyScope: HistoryScope
    @Published private(set) var checkpointCount = 0

    @Published var syncAction: SyncAction?
    @Published var toast: ToastMessage?
    @Published var drawer: DrawerContent?
    @Published private(set) var commitDetail: CommitDetail?
    @Published private(set) var commitDetailError: String?
    /// The repository changed on disk while the user was reading; refresh waits for a click.
    @Published private(set) var hasPendingUpdate = false
    @Published var isSearching = false
    /// Reported by the graph; not published because it only gates background refreshes.
    var isGraphScrolled = false

    var historyOptions: HistoryOptions {
        HistoryOptions(scope: historyScope, showCheckpoints: showCheckpoints)
    }

    var selectedCommitHash: String? {
        if case let .commit(row) = drawer { return row.fullHash }
        return nil
    }

    func synchronize(_ action: SyncAction, target: SyncTarget, repository: Repository) async {
        guard syncAction == nil else { return }
        syncAction = action
        toast = nil
        do {
            try await gitService.synchronize(action, repository: repository, expected: target)
            showToast(ToastMessage(text: "\(action.rawValue) completed"))
        } catch {
            showToast(ToastMessage(text: "\(action.rawValue) failed", isError: true, details: error.localizedDescription))
        }
        await refreshSelectedRepository(resetScroll: false)
        syncAction = nil
    }

    func syncTarget() async throws -> SyncTarget {
        guard let repository = selectedRepository else { throw SyncError(message: "Select a repository.") }
        return try await gitService.target(for: repository)
    }

    /// Successes fade on their own; failures stay until dismissed so the reason is never missed.
    func showToast(_ message: ToastMessage) {
        toast = message
        guard !message.isError else { return }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if toast?.id == message.id { toast = nil }
        }
    }

    func showToastDetails() {
        guard let toast else { return }
        drawer = .error(title: toast.text, message: toast.details ?? toast.text)
        self.toast = nil
    }

    func copyToPasteboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showToast(ToastMessage(text: "Copied \(label)"))
    }

    // MARK: - Drawer

    func toggleChangesDrawer() {
        drawer = drawer == .changes ? nil : .changes
    }

    func showCommit(_ row: GitGraphRow) {
        if selectedCommitHash == row.fullHash {
            drawer = nil
            return
        }
        drawer = .commit(row)
        commitDetail = nil
        commitDetailError = nil
        guard let repository = selectedRepository else { return }
        Task {
            do {
                let detail = try await gitService.commitDetail(for: repository, hash: row.fullHash)
                guard selectedCommitHash == row.fullHash else { return }
                commitDetail = detail
            } catch {
                guard selectedCommitHash == row.fullHash else { return }
                commitDetailError = error.localizedDescription
            }
        }
    }

    // MARK: - History

    @Published var historyQuery = ""
    @Published var historySearchField: HistorySearchField = .message
    @Published var historyLoading = false
    @Published var historyHasMore = false
    @Published var historyError: String?
    @Published var historyIdentity = UUID()
    private var historyGeneration = UUID()
    private var historyContext: HistoryContext?
    private var historyRows: [GitGraphRow] = []

    private var trimmedQuery: String {
        historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setShowCheckpoints(_ newValue: Bool) {
        guard newValue != showCheckpoints else { return }
        showCheckpoints = newValue
        saveSettings()
        Task { await resetHistory() }
    }

    func setHistoryScope(_ newValue: HistoryScope) {
        guard newValue != historyScope else { return }
        historyScope = newValue
        saveSettings()
        Task { await resetHistory() }
    }

    private var searchDebounce: Task<Void, Never>?

    /// Debounced so typing does not run one `git log` per keystroke.
    func scheduleSearch() {
        searchDebounce?.cancel()
        searchDebounce = Task {
            do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            await resetHistory()
        }
    }

    func closeSearch() {
        isSearching = false
        historyQuery = ""
    }

    /// Recreates the graph at the top; the fresh view reports no scroll until the user scrolls again.
    private func resetGraphPosition() {
        historyIdentity = UUID()
        isGraphScrolled = false
    }

    func resetHistory() async {
        historyGeneration = UUID()
        resetGraphPosition()
        historyLoading = false
        historyHasMore = true
        historyError = nil
        historyContext = nil
        historyRows = []
        currentSnapshot?.graphRows = []
        currentSnapshot?.graphEdges = []
        currentSnapshot?.graphText = trimmedQuery.isEmpty ? "Loading history…" : "Searching history…"
        await loadMoreHistory()
    }

    func loadMoreHistory() async {
        guard !historyLoading, historyHasMore, let repository = selectedRepository,
              currentSnapshot?.repositoryID == repository.id, currentSnapshot?.errorMessage == nil else { return }
        let generation = historyGeneration
        historyLoading = true
        historyError = nil
        let query = historyQuery
        let field = historySearchField
        let options = historyOptions
        do {
            let page = try await gitService.history(for: repository, context: historyContext, options: options,
                offset: historyRows.count, limit: commitLimit, query: query, field: field)
            guard generation == historyGeneration, selectedRepositoryID == repository.id,
                  query == historyQuery, field == historySearchField, options == historyOptions else { return }
            historyContext = page.context
            checkpointCount = page.context.checkpointCount
            var known = Set(historyRows.map(\.fullHash))
            historyRows += page.rows.filter { known.insert($0.fullHash).inserted }
            let layout = gitService.arrangeHistory(historyRows, filtered: !trimmedQuery.isEmpty)
            currentSnapshot?.graphRows = layout.rows
            currentSnapshot?.graphEdges = layout.edges
            currentSnapshot?.graphText = trimmedQuery.isEmpty ? "No commits yet." : "No matching commits."
            currentSnapshot?.checkpointCount = page.context.checkpointCount
            historyHasMore = page.hasMore
        } catch {
            guard generation == historyGeneration, selectedRepositoryID == repository.id else { return }
            historyError = error.localizedDescription
        }
        if generation == historyGeneration { historyLoading = false }
    }

    // MARK: - Automatic refresh

    private var watcher: GitDirectoryWatcher?
    private var watchedRepositoryID: UUID?
    private var isPopoverVisible = false
    private var changeCheck: Task<Void, Never>?
    private var changeCheckQueued = false

    func popoverDidAppear() {
        isPopoverVisible = true
        updateWatcher()
        Task { await refreshAll() }
    }

    func popoverDidDisappear() {
        isPopoverVisible = false
        updateWatcher()
    }

    func applyPendingUpdate() {
        Task { await refreshSelectedRepository() }
    }

    /// Watches the selected repository's git directory only while the popover is on screen.
    private func updateWatcher() {
        let target = isPopoverVisible ? selectedRepository : nil
        guard target?.id != watchedRepositoryID || (target == nil && watcher != nil) else { return }
        watcher?.stop()
        watcher = nil
        watchedRepositoryID = target?.id
        guard let target else { return }
        Task { [weak self] in
            guard let self else { return }
            let directories = await gitService.gitDirectories(for: target)
            guard watchedRepositoryID == target.id, watcher == nil, !directories.isEmpty else { return }
            let newWatcher = GitDirectoryWatcher(directories: directories) { [weak self] in
                Task { @MainActor in self?.repositoryDidChangeOnDisk() }
            }
            watcher = newWatcher
            newWatcher.start()
        }
    }

    private func repositoryDidChangeOnDisk() {
        guard changeCheck == nil else {
            changeCheckQueued = true
            return
        }
        changeCheck = Task {
            repeat {
                changeCheckQueued = false
                await checkForExternalChange()
            } while changeCheckQueued && !Task.isCancelled
            changeCheck = nil
        }
    }

    private func checkForExternalChange() async {
        // Our own refresh or sync will pick the change up; wait for it instead of racing it.
        var waited = 0
        while (isLoading || syncAction != nil || historyLoading) && waited < 80 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            waited += 1
        }
        guard isPopoverVisible, let repository = selectedRepository,
              let snapshot = currentSnapshot, snapshot.repositoryID == repository.id,
              let token = await gitService.changeToken(for: repository),
              selectedRepositoryID == repository.id, token != snapshot.changeToken else { return }
        // Never move the list under a user who is reading older pages, searching or inspecting.
        let isAtRest = historyRows.count <= commitLimit && trimmedQuery.isEmpty && !isSearching
            && drawer == nil && !isGraphScrolled
        if isAtRest {
            await refreshSelectedRepository(resetScroll: false)
        } else {
            hasPendingUpdate = true
        }
    }

    private let store: RepositoryStore
    private let gitService: GitService

    init(
        store: RepositoryStore = RepositoryStore(),
        gitService: GitService = GitService()
    ) {
        self.store = store
        self.gitService = gitService

        let settings = store.load()
        self.repositories = settings.repositories
        self.selectedRepositoryID = settings.selectedRepositoryID
        self.commitLimit = settings.commitLimit
        self.showCheckpoints = settings.showCheckpoints
        self.historyScope = settings.historyScope
        self.currentSnapshot = nil
        self.summariesByRepositoryID = [:]
        self.isLoading = false
        self.errorMessage = nil
        self.isShowingSettings = false

        Task {
            await refreshSelectedRepository()
            await refreshAllRepositorySummaries()
        }
    }

    var selectedRepository: Repository? {
        guard let selectedRepositoryID else {
            return nil
        }
        return repositories.first { $0.id == selectedRepositoryID }
    }

    func menuBarTitle(maxLength: Int = 24) -> String {
        guard let repository = selectedRepository else {
            return "\u{2442} GitTwig"
        }

        let name = repository.displayName
        let branch = currentSnapshot?.branchName
            ?? summariesByRepositoryID[repository.id]?.branchName
            ?? "..."
        let status = currentSnapshot?.statusText
            ?? summariesByRepositoryID[repository.id]?.statusText
            ?? ""
        let visibleStatus = status == "\u{2713}" ? "" : status
        let suffix = visibleStatus.isEmpty ? "" : " \(visibleStatus)"
        let titleBudget = max(maxLength - "\u{2442} ".count - suffix.count, 8)
        let splitBudget = max(titleBudget - 1, 7)
        let nameBudget = max(4, splitBudget / 2)
        let branchBudget = max(3, splitBudget - nameBudget)
        let compactTitle = "\(name.gitTwigTruncated(to: nameBudget)):\(branch.gitTwigTruncated(to: branchBudget))"

        return "\u{2442} \(compactTitle)\(suffix)".gitTwigTruncated(to: maxLength)
    }

    func summary(for repository: Repository) -> RepositorySummary? {
        summariesByRepositoryID[repository.id]
    }

    private var activeRepositoryPanel: NSOpenPanel?
    private let lastRepositoryDirectoryKey = "lastRepositoryDirectory"

    func addRepository() {
        let rememberedPath = UserDefaults.standard.string(forKey: lastRepositoryDirectoryKey)
        let preferredURL = rememberedPath.map { URL(fileURLWithPath: $0) }
            ?? selectedRepository.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent() }
            ?? FileManager.default.homeDirectoryForCurrentUser
        presentRepositoryPanel(
            title: "Add Repository",
            message: "Choose a Git repository folder. Use ⇧⌘G to enter a path.",
            prompt: "Add",
            directoryURL: preferredURL
        ) { [weak self] url in
            Task { await self?.addRepository(at: url) }
        }
    }

    func chooseAgain(for repository: Repository) {
        presentRepositoryPanel(
            title: "Choose Repository Again",
            message: "Choose the Git repository folder for \(repository.displayName).",
            prompt: "Choose",
            directoryURL: URL(fileURLWithPath: repository.path)
        ) { [weak self] url in
            Task { await self?.updateRepository(repository, to: url) }
        }
    }

    func removeRepository(_ repository: Repository) {
        repositories.removeAll { $0.id == repository.id }
        summariesByRepositoryID[repository.id] = nil

        if selectedRepositoryID == repository.id {
            selectedRepositoryID = repositories.first?.id
            currentSnapshot = nil
        }

        saveSettings()

        Task {
            await refreshSelectedRepository()
            await refreshAllRepositorySummaries()
        }
    }

    func selectRepository(_ repository: Repository) {
        historyGeneration = UUID()
        historyLoading = false
        selectedRepositoryID = repository.id
        currentSnapshot = nil
        drawer = nil
        toast = nil
        hasPendingUpdate = false
        saveSettings()

        Task {
            await refreshSelectedRepository()
        }
    }

    private var refreshGeneration = UUID()

    /// Reloads status and the first history page in one pass.
    /// `resetScroll: false` keeps the list in place (background refreshes).
    func refreshSelectedRepository(resetScroll: Bool = true) async {
        let refresh = UUID()
        refreshGeneration = refresh
        historyGeneration = UUID()
        historyLoading = false
        updateWatcher()
        guard let repository = selectedRepository else {
            currentSnapshot = nil
            isLoading = false
            return
        }

        let repositoryID = repository.id
        isLoading = true
        errorMessage = nil

        let options = historyOptions
        let isSearch = !trimmedQuery.isEmpty
        // Replacing several loaded pages with page one in place would silently shorten the list.
        let keepPosition = !resetScroll && historyRows.count <= commitLimit
        let snapshot = await gitService.snapshot(for: repository, commitLimit: commitLimit,
                                                 options: options, includeHistory: !isSearch)
        guard refresh == refreshGeneration, selectedRepositoryID == repositoryID else { return }
        summariesByRepositoryID[repositoryID] = RepositorySummary(
            repositoryID: snapshot.repositoryID,
            branchName: snapshot.branchName,
            isDirty: snapshot.isDirty,
            ahead: snapshot.ahead,
            behind: snapshot.behind,
            errorMessage: snapshot.errorMessage,
            updatedAt: snapshot.updatedAt
        )

        currentSnapshot = snapshot
        checkpointCount = snapshot.checkpointCount
        hasPendingUpdate = false
        isLoading = false

        // The snapshot already carries page one; only searches (or settings changed mid-flight) query again.
        if snapshot.errorMessage == nil, isSearch || !trimmedQuery.isEmpty || options != historyOptions {
            await resetHistory()
            return
        }
        historyRows = snapshot.graphRows
        historyContext = snapshot.historyContext
        historyHasMore = snapshot.hasMoreHistory
        historyError = nil
        if !keepPosition { resetGraphPosition() }
    }

    func refreshAllRepositorySummaries() async {
        let repositories = repositories
        for repository in repositories {
            let summary = await gitService.summary(for: repository)
            summariesByRepositoryID[repository.id] = summary
        }
    }

    func refreshAll() async {
        await refreshSelectedRepository()
        await refreshAllRepositorySummaries()
    }

    func renameRepository(_ repository: Repository, displayName: String) {
        guard let index = repositories.firstIndex(where: { $0.id == repository.id }) else {
            return
        }

        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        repositories[index].displayName = trimmedName.isEmpty
            ? PathDisplayName.name(for: repositories[index].path)
            : trimmedName
        saveSettings()
    }

    func moveRepositories(from source: IndexSet, to destination: Int) {
        repositories.move(fromOffsets: source, toOffset: destination)
        saveSettings()
    }

    func moveRepository(_ repository: Repository, direction: Int) {
        guard let index = repositories.firstIndex(where: { $0.id == repository.id }) else {
            return
        }

        let targetIndex = index + direction
        guard repositories.indices.contains(targetIndex) else {
            return
        }

        repositories.swapAt(index, targetIndex)
        saveSettings()
    }

    func updateCommitLimit(_ newValue: Int) {
        commitLimit = min(max(newValue, 5), 200)
        saveSettings()

        Task {
            await refreshSelectedRepository()
        }
    }

    func quit() {
        NSApplication.shared.terminate(nil)
    }

    func openInFinder(_ repository: Repository) {
        let url = existingFinderURL(for: repository.path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func presentRepositoryPanel(
        title: String,
        message: String,
        prompt: String,
        directoryURL: URL,
        onSelection: @escaping (URL) -> Void
    ) {
        if let panel = activeRepositoryPanel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSApplication.shared.keyWindow?.screen
            ?? NSScreen.main
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = prompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = true
        panel.directoryURL = RepositoryPanelLocation.existingDirectory(startingAt: directoryURL)
        panel.setContentSize(NSSize(width: 760, height: 500))
        if let screen {
            panel.setFrameOrigin(RepositoryPanelLocation.centeredOrigin(
                panelSize: panel.frame.size, visibleFrame: screen.visibleFrame
            ))
        }
        activeRepositoryPanel = panel
        NSApplication.shared.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self else { return }
            self.activeRepositoryPanel = nil
            guard response == .OK, let url = panel.url else { return }
            UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: self.lastRepositoryDirectoryKey)
            onSelection(url)
        }
    }

    private func addRepository(at url: URL) async {
        isLoading = true
        errorMessage = nil

        do {
            let topLevelPath = try await gitService.topLevelPath(for: url.path)
            let topLevelURL = URL(fileURLWithPath: topLevelPath)

            if let existing = repositories.first(where: { $0.path == topLevelPath }) {
                selectRepository(existing)
                isLoading = false
                return
            }

            let bookmarkData = try? topLevelURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            let repository = Repository(
                displayName: PathDisplayName.name(for: topLevelPath),
                path: topLevelPath,
                bookmarkData: bookmarkData
            )

            repositories.append(repository)
            selectedRepositoryID = repository.id
            currentSnapshot = nil
            saveSettings()

            await refreshSelectedRepository()
            await refreshAllRepositorySummaries()
        } catch {
            errorMessage = "Selected folder is not a Git repository.\n\n\(error.localizedDescription)"
        }

        isLoading = false
    }

    private func updateRepository(_ repository: Repository, to url: URL) async {
        isLoading = true
        errorMessage = nil

        do {
            let oldPath = repository.path
            let topLevelPath = try await gitService.topLevelPath(for: url.path)

            if let existing = repositories.first(where: { $0.id != repository.id && $0.path == topLevelPath }) {
                selectRepository(existing)
                errorMessage = "That repository is already registered."
                isLoading = false
                return
            }

            guard let index = repositories.firstIndex(where: { $0.id == repository.id }) else {
                isLoading = false
                return
            }

            let topLevelURL = URL(fileURLWithPath: topLevelPath)
            let bookmarkData = try? topLevelURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )

            let oldDefaultName = PathDisplayName.name(for: oldPath)
            if repositories[index].displayName == oldDefaultName {
                repositories[index].displayName = PathDisplayName.name(for: topLevelPath)
            }
            repositories[index].path = topLevelPath
            repositories[index].bookmarkData = bookmarkData
            selectedRepositoryID = repositories[index].id
            currentSnapshot = nil
            saveSettings()

            await refreshSelectedRepository()
            await refreshAllRepositorySummaries()
        } catch {
            errorMessage = "Selected folder is not a Git repository.\n\n\(error.localizedDescription)"
        }

        isLoading = false
    }

    private func saveSettings() {
        store.save(
            AppSettings(
                repositories: repositories,
                selectedRepositoryID: selectedRepositoryID,
                commitLimit: commitLimit,
                showCheckpoints: showCheckpoints,
                historyScope: historyScope
            )
        )
    }

    private func existingFinderURL(for path: String) -> URL {
        var url = URL(fileURLWithPath: path)
        var isDirectory: ObjCBool = false

        while !FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path {
                return URL(fileURLWithPath: "/")
            }
            url = parent
        }

        return url
    }
}

private extension String {
    func gitTwigTruncated(to maxLength: Int) -> String {
        guard count > maxLength, maxLength > 1 else {
            return self
        }
        let endIndex = index(startIndex, offsetBy: maxLength - 1)
        return String(self[..<endIndex]) + "\u{2026}"
    }
}
