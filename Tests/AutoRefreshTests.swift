import XCTest
@testable import GitTwig

/// Drives the real FSEvents watcher through the view model on a throwaway repository.
@MainActor
final class AutoRefreshTests: XCTestCase {
    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    func testExternalChangesRefreshAtRestAndWaitWhileReading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runner = GitCommandRunner()
        func commit(_ message: String) async throws {
            _ = try await runner.runGit(arguments: ["-C", root, "-c", "user.name=Auto", "-c", "user.email=auto@example.com",
                                                    "commit", "--allow-empty", "-m", message])
        }
        _ = try await runner.runGit(arguments: ["-C", root, "init", "-b", "main"])
        try await commit("first")

        let suite = "GitTwigTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RepositoryStore(defaults: defaults)
        let repository = Repository(displayName: "auto", path: root)
        store.save(AppSettings(repositories: [repository], selectedRepositoryID: repository.id))
        let viewModel = AppViewModel(store: store)
        func subjects() -> [String] { viewModel.currentSnapshot?.graphRows.map(\.subject) ?? [] }

        viewModel.popoverDidAppear()
        defer { viewModel.popoverDidDisappear() }
        let loaded = await waitUntil { subjects() == ["first"] && !viewModel.isLoading }
        XCTAssertTrue(loaded)
        // Give the watcher time to attach before changing the repository from outside.
        try await Task.sleep(nanoseconds: 1_000_000_000)

        // At rest (page one, top of list, nothing open): refresh silently.
        try await commit("second")
        let refreshed = await waitUntil { subjects() == ["second", "first"] }
        XCTAssertTrue(refreshed, "an outside commit should appear on its own")
        XCTAssertFalse(viewModel.hasPendingUpdate)

        // While a drawer is open the list must not move; offer the update instead.
        let settled = await waitUntil { !viewModel.isLoading }
        XCTAssertTrue(settled)
        viewModel.drawer = .changes
        try await commit("third")
        let offered = await waitUntil { viewModel.hasPendingUpdate }
        XCTAssertTrue(offered, "an outside commit should raise the update pill while reading")
        XCTAssertEqual(subjects(), ["second", "first"])

        viewModel.applyPendingUpdate()
        let applied = await waitUntil { subjects() == ["third", "second", "first"] }
        XCTAssertTrue(applied)
        XCTAssertFalse(viewModel.hasPendingUpdate)

        // Scrolled away from the top counts as reading too.
        let settledAgain = await waitUntil { !viewModel.isLoading }
        XCTAssertTrue(settledAgain)
        viewModel.drawer = nil
        viewModel.isGraphScrolled = true
        try await commit("fourth")
        let offeredAgain = await waitUntil { viewModel.hasPendingUpdate }
        XCTAssertTrue(offeredAgain)
        XCTAssertEqual(subjects().first, "third")

        // Once hidden, nothing is watched.
        viewModel.popoverDidDisappear()
        viewModel.applyPendingUpdate()
        let caughtUp = await waitUntil { subjects().first == "fourth" && !viewModel.isLoading }
        XCTAssertTrue(caughtUp)
        XCTAssertFalse(viewModel.isGraphScrolled, "a rebuilt list starts at the top")
        try await commit("fifth")
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(subjects().first, "fourth")
        XCTAssertFalse(viewModel.hasPendingUpdate)
    }
}
