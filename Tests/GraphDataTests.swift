import XCTest
@testable import GitTwig

final class GraphDataTests: XCTestCase {
    private let runner = GitCommandRunner()
    private let identity = ["-c", "user.name=Graph Tester", "-c", "user.email=graph@example.com"]

    private func makeRepository() async throws -> (path: String, cleanup: () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try await runner.runGit(arguments: ["-C", root.path, "init", "-b", "main"])
        return (root.path, { try? FileManager.default.removeItem(at: root) })
    }

    @discardableResult
    private func git(_ path: String, _ args: [String]) async throws -> String {
        try await runner.runGit(arguments: ["-C", path] + identity + args).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func commit(_ path: String, _ message: String) async throws -> String {
        try await git(path, ["commit", "--allow-empty", "-m", message])
        return try await git(path, ["rev-parse", "HEAD"])
    }

    // MARK: - Settings

    func testSettingsDecodeWithoutNewKeysKeepsRepositories() throws {
        let id = UUID()
        let legacy = """
        {"repositories":[{"id":"\(id.uuidString)","displayName":"Legacy","path":"/tmp/legacy","createdAt":0,"bookmarkData":"AAEC"}],
         "selectedRepositoryID":"\(id.uuidString)","commitLimit":60}
        """
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(settings.repositories.map(\.displayName), ["Legacy"])
        XCTAssertEqual(settings.repositories.first?.bookmarkData, Data([0, 1, 2]))
        XCTAssertEqual(settings.selectedRepositoryID, id)
        XCTAssertEqual(settings.commitLimit, 60)
        XCTAssertFalse(settings.showCheckpoints)
        XCTAssertEqual(settings.historyScope, .all)

        // Unknown or malformed optional values must not discard the repositories either.
        let odd = """
        {"repositories":[{"id":"\(id.uuidString)","displayName":"Legacy","path":"/tmp/legacy","createdAt":0}],
         "showCheckpoints":"yes","historyScope":"Sideways","futureKey":1}
        """
        let tolerant = try JSONDecoder().decode(AppSettings.self, from: Data(odd.utf8))
        XCTAssertEqual(tolerant.repositories.count, 1)
        XCTAssertFalse(tolerant.showCheckpoints)
        XCTAssertEqual(tolerant.commitLimit, AppSettings.defaultCommitLimit)

        var current = settings
        current.showCheckpoints = true
        current.historyScope = .current
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(current))
        XCTAssertEqual(roundTrip, current)
    }

    func testStoreSurvivesLegacyPayload() throws {
        let suite = "GitTwigTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID()
        let legacy = """
        {"repositories":[{"id":"\(id.uuidString)","displayName":"Legacy","path":"/tmp/legacy","createdAt":0}],"commitLimit":40}
        """
        defaults.set(Data(legacy.utf8), forKey: "gitTwig.settings.v1")
        let loaded = RepositoryStore(defaults: defaults).load()
        XCTAssertEqual(loaded.repositories.map(\.id), [id])
        XCTAssertEqual(loaded.selectedRepositoryID, id)
        XCTAssertFalse(loaded.showCheckpoints)
    }

    // MARK: - Checkpoints

    func testCheckpointRefsAreHiddenUntilEnabledAndHeadKeepsLaneZero() async throws {
        let (path, cleanup) = try await makeRepository()
        defer { cleanup() }
        _ = try await commit(path, "first")
        let head = try await commit(path, "second")
        let tree = try await git(path, ["rev-parse", "HEAD^{tree}"])

        // Two chained checkpoint commits on top of HEAD: topology lists them above HEAD.
        let checkpointA = try await git(path, ["commit-tree", tree, "-p", head, "-m", "t3 checkpoint a"])
        let checkpointB = try await git(path, ["commit-tree", tree, "-p", checkpointA, "-m", "t3 checkpoint b"])
        let t3Ref = "refs/t3/orchestration-v2/checkpoints/ZDEyNzVlNzIyYjMx/ordinal/3"
        try await git(path, ["update-ref", "refs/t3/orchestration-v2/checkpoints/ZDEyNzVlNzIyYjMx/ordinal/2", checkpointA])
        try await git(path, ["update-ref", t3Ref, checkpointB])
        // A checkpoint ref on a commit that real history already contains adds nothing.
        try await git(path, ["update-ref", "refs/codex/sessions/base", head])
        // Tools also store bare trees; those are not commits and must never reach `git log`.
        try await git(path, ["update-ref", "refs/codex/turn-diffs/checkpoints/abcdef123456/tree", tree])
        try await git(path, ["update-ref", "refs/t3/trees/latest", tree])
        // Always-excluded namespaces, even though they point at commits.
        let hidden = try await git(path, ["commit-tree", tree, "-p", head, "-m", "internal"])
        for ref in ["refs/notes/commits", "refs/stash", "refs/replace/x", "refs/original/refs/heads/main",
                    "refs/bisect/bad", "refs/prefetch/remotes/origin/main", "refs/rewritten/onto", "refs/unknown/thing"] {
            try await git(path, ["update-ref", ref, hidden])
        }

        let service = GitService()
        let repository = Repository(displayName: "checkpoints", path: path)

        let off = try await service.history(for: repository, offset: 0, limit: 50, query: "", field: .message)
        XCTAssertEqual(off.rows.map(\.subject), ["second", "first"])
        XCTAssertEqual(off.context.checkpointCount, 2)
        XCTAssertFalse(off.rows.contains(where: \.isCheckpoint))

        let on = try await service.history(for: repository, options: HistoryOptions(showCheckpoints: true),
                                           offset: 0, limit: 50, query: "", field: .message)
        XCTAssertEqual(on.rows.map(\.subject), ["t3 checkpoint b", "t3 checkpoint a", "second", "first"])
        XCTAssertEqual(on.context.checkpointCount, 2)
        XCTAssertEqual(on.rows.filter(\.isCheckpoint).map(\.fullHash), [checkpointB, checkpointA])
        XCTAssertEqual(on.rows[0].checkpoint?.label, "Checkpoint #3 · T3 · ZDEyNz")
        XCTAssertEqual(on.rows[0].checkpoint?.refNames, [t3Ref])
        XCTAssertTrue(on.rows.allSatisfy { $0.decorations.allSatisfy { $0.kind != .other } })

        // HEAD is not the first row, yet it stays on lane 0 with the main line below it.
        let layout = service.arrangeHistory(on.rows, filtered: false)
        XCTAssertFalse(layout.rows[0].isHead)
        let headRow = try XCTUnwrap(layout.rows.first(where: \.isHead))
        XCTAssertEqual(headRow.fullHash, head)
        XCTAssertEqual(headRow.column, 0)
        XCTAssertEqual(headRow.colorIndex, 0)
        XCTAssertEqual(layout.rows.last?.column, 0)
        XCTAssertEqual(layout.rows.filter(\.isCheckpoint).map(\.column),
                       [GitGraphRow.checkpointRailColumn, GitGraphRow.checkpointRailColumn])
        XCTAssertTrue(layout.edges.contains { $0.fromHash == checkpointA && $0.toHash == head && $0.isCheckpoint })

        // The snapshot uses the same pipeline and reports the count either way.
        let snapshotOff = await service.snapshot(for: repository, commitLimit: 50)
        XCTAssertNil(snapshotOff.errorMessage)
        XCTAssertEqual(snapshotOff.checkpointCount, 2)
        XCTAssertEqual(snapshotOff.graphRows.count, 2)
        let snapshotOn = await service.snapshot(for: repository, commitLimit: 50, options: HistoryOptions(showCheckpoints: true))
        XCTAssertEqual(snapshotOn.graphRows.count, 4)
        XCTAssertEqual(snapshotOn.graphRows.first(where: \.isHead)?.column, 0)

        // Search follows the same switch, including direct hash lookups.
        let hashOff = try await service.history(for: repository, offset: 0, limit: 5,
                                                query: String(checkpointB.prefix(12)), field: .hash)
        XCTAssertTrue(hashOff.rows.isEmpty)
        let hashOn = try await service.history(for: repository, options: HistoryOptions(showCheckpoints: true),
                                               offset: 0, limit: 5, query: String(checkpointB.prefix(12)), field: .hash)
        XCTAssertEqual(hashOn.rows.map(\.fullHash), [checkpointB])
        let grepOff = try await service.history(for: repository, offset: 0, limit: 5, query: "t3 checkpoint", field: .message)
        XCTAssertTrue(grepOff.rows.isEmpty)
        let grepOn = try await service.history(for: repository, options: HistoryOptions(showCheckpoints: true),
                                               offset: 0, limit: 5, query: "t3 checkpoint", field: .message)
        XCTAssertEqual(grepOn.rows.count, 2)
        XCTAssertTrue(grepOn.rows.allSatisfy(\.isCheckpoint))
    }

    func testManyCheckpointRefsAreFedThroughStdin() async throws {
        let (path, cleanup) = try await makeRepository()
        defer { cleanup() }
        let head = try await commit(path, "base")
        let tree = try await git(path, ["rev-parse", "HEAD^{tree}"])
        // Long ref names × many refs would overflow argv; update-ref --stdin creates them in one go.
        var script = ""
        let padding = String(repeating: "x", count: 200)
        for index in 0..<300 {
            let hash = try await git(path, ["commit-tree", tree, "-p", head, "-m", "checkpoint \(index)"])
            script += "update \("refs/t3/checkpoints/\(padding)\(index)/ordinal/\(index)") \(hash)\n"
        }
        _ = try await runner.runGit(arguments: ["-C", path, "update-ref", "--stdin"], stdin: script)

        let service = GitService()
        let repository = Repository(displayName: "many", path: path)
        let on = try await service.history(for: repository, options: HistoryOptions(showCheckpoints: true),
                                           offset: 0, limit: 400, query: "", field: .message)
        XCTAssertEqual(on.context.checkpointCount, 300)
        XCTAssertEqual(on.rows.count, 301)
        XCTAssertEqual(service.arrangeHistory(on.rows, filtered: false).rows.last?.column, 0)
    }

    // MARK: - Decorations

    func testSlashBranchesAreLocalAndRemotesAreRemote() async throws {
        let (path, cleanup) = try await makeRepository()
        defer { cleanup() }
        let head = try await commit(path, "only")
        try await git(path, ["branch", "feature/test"])
        try await git(path, ["branch", "local/original-main"])
        try await git(path, ["update-ref", "refs/remotes/origin/main", head])
        try await git(path, ["update-ref", "refs/remotes/origin/feature/test", head])
        try await git(path, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
        try await git(path, ["tag", "release/1.0"])

        let page = try await GitService().history(for: Repository(displayName: "refs", path: path),
                                                  offset: 0, limit: 5, query: "", field: .message)
        let decorations = try XCTUnwrap(page.rows.first?.decorations)
        func kind(_ text: String) -> GitDecoration.Kind? { decorations.first { $0.text == text }?.kind }
        XCTAssertEqual(kind("HEAD"), .head)
        XCTAssertEqual(kind("main"), .localBranch)
        XCTAssertEqual(kind("feature/test"), .localBranch)
        XCTAssertEqual(kind("local/original-main"), .localBranch)
        XCTAssertEqual(kind("origin/main"), .remoteBranch)
        XCTAssertEqual(kind("origin/feature/test"), .remoteBranch)
        XCTAssertEqual(kind("release/1.0"), .tag)
        XCTAssertNil(kind("origin/HEAD"))
        XCTAssertEqual(decorations.first { $0.isCurrentBranch }?.text, "main")

        let pills = DecorationPill.pills(for: decorations)
        XCTAssertEqual(pills.first?.text, "main")
        XCTAssertEqual(pills.first?.syncedRemotes, ["origin"])
        XCTAssertEqual(pills.first { $0.text == "feature/test" }?.syncedRemotes, ["origin"])
        XCTAssertFalse(pills.contains { $0.kind == .remoteBranch })
        XCTAssertFalse(pills.contains { $0.kind == .head })
        XCTAssertEqual(pills.map(\.text).sorted(), ["feature/test", "local/original-main", "main", "release/1.0"])
    }

    func testPillMergeRequiresExactRemoteBranchName() {
        let decorations = GitDecoration.parse(
            fullDecorations: "HEAD -> refs/heads/fix, refs/remotes/origin/alice/fix, refs/remotes/upstream/fix")
        let pills = DecorationPill.pills(for: decorations)
        XCTAssertEqual(pills.map(\.text), ["fix", "origin/alice/fix"])
        XCTAssertEqual(pills.first?.syncedRemotes, ["upstream"])
        XCTAssertEqual(pills.first?.tooltip, "fix · upstream/fix")
    }

    func testDetachedHeadGetsItsOwnPill() {
        let decorations = GitDecoration.parse(fullDecorations: "HEAD, tag: refs/tags/v1, refs/remotes/origin/dev")
        XCTAssertEqual(decorations.map(\.kind), [.head, .tag, .remoteBranch])
        XCTAssertEqual(DecorationPill.pills(for: decorations).map(\.text), ["HEAD", "origin/dev", "v1"])
    }

    // MARK: - Scope

    func testAllAndCurrentScopes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = root.appendingPathComponent("remote.git").path
        let path = root.appendingPathComponent("local").path
        _ = try await runner.runGit(arguments: ["-C", root.path, "init", "--bare", "-b", "main", remote])
        _ = try await runner.runGit(arguments: ["-C", root.path, "clone", remote, path])
        try await git(path, ["checkout", "-b", "main"])
        _ = try await commit(path, "shared base")
        try await git(path, ["push", "-u", "origin", "main"])
        // Upstream moves ahead of the local branch.
        _ = try await commit(path, "upstream only")
        try await git(path, ["push"])
        try await git(path, ["reset", "--hard", "HEAD~1"])
        _ = try await commit(path, "local only")
        // An unrelated branch and tag that Current must ignore.
        try await git(path, ["checkout", "-b", "side/topic", "HEAD~1"])
        _ = try await commit(path, "side work")
        try await git(path, ["tag", "side-tag"])
        try await git(path, ["checkout", "main"])

        let service = GitService()
        let repository = Repository(displayName: "scope", path: path)
        let all = try await service.history(for: repository, options: HistoryOptions(scope: .all),
                                            offset: 0, limit: 20, query: "", field: .message)
        XCTAssertEqual(Set(all.rows.map(\.subject)), ["local only", "upstream only", "side work", "shared base"])

        let current = try await service.history(for: repository, options: HistoryOptions(scope: .current),
                                                offset: 0, limit: 20, query: "", field: .message)
        XCTAssertEqual(Set(current.rows.map(\.subject)), ["local only", "upstream only", "shared base"])
        XCTAssertEqual(current.context.options.scope, .current)

        let search = try await service.history(for: repository, options: HistoryOptions(scope: .current),
                                               offset: 0, limit: 20, query: "side work", field: .message)
        XCTAssertTrue(search.rows.isEmpty)
        let searchAll = try await service.history(for: repository, offset: 0, limit: 20, query: "side work", field: .message)
        XCTAssertEqual(searchAll.rows.count, 1)

        // HEAD keeps lane 0 in both scopes even when other tips sort above it.
        for page in [all, current] {
            let layout = service.arrangeHistory(page.rows, filtered: false)
            XCTAssertEqual(layout.rows.first(where: \.isHead)?.column, 0)
            XCTAssertEqual(layout.rows.first { $0.subject == "shared base" }?.column, 0)
            XCTAssertEqual(Set(layout.rows.map(\.column)).count > 1, true)
        }

        let snapshot = await service.snapshot(for: repository, commitLimit: 20, options: HistoryOptions(scope: .current))
        XCTAssertEqual(snapshot.graphRows.count, 3)
        XCTAssertEqual(snapshot.upstream, "origin/main")
        XCTAssertEqual(snapshot.ahead, 1)
        XCTAssertEqual(snapshot.behind, 1)
    }

    // MARK: - Details and change detection

    func testCommitDetailListsFilesAndLineCounts() async throws {
        let (path, cleanup) = try await makeRepository()
        defer { cleanup() }
        try "one\ntwo\nthree\n".write(toFile: path + "/a.txt", atomically: true, encoding: .utf8)
        try await git(path, ["add", "."])
        try await git(path, ["commit", "-m", "Add a", "-m", "Body line one.\nBody line two."])
        try "one\n2\nthree\nfour\n".write(toFile: path + "/a.txt", atomically: true, encoding: .utf8)
        try "new\n".write(toFile: path + "/dir with space.txt", atomically: true, encoding: .utf8)
        try await git(path, ["add", "."])
        try await git(path, ["commit", "-m", "Change a"])
        let head = try await git(path, ["rev-parse", "HEAD"])

        let service = GitService()
        let repository = Repository(displayName: "detail", path: path)
        let detail = try await service.commitDetail(for: repository, hash: head)
        XCTAssertEqual(detail.fullHash, head)
        XCTAssertEqual(detail.subject, "Change a")
        XCTAssertEqual(detail.authorName, "Graph Tester")
        XCTAssertEqual(detail.parents.count, 1)
        XCTAssertEqual(detail.files.map(\.path).sorted(), ["a.txt", "dir with space.txt"])
        XCTAssertEqual(detail.files.first { $0.path == "a.txt" }?.added, 2)
        XCTAssertEqual(detail.files.first { $0.path == "a.txt" }?.deleted, 1)
        XCTAssertEqual(detail.totalAdded, 3)

        let rootDetail = try await service.commitDetail(for: repository, hash: detail.parents[0])
        XCTAssertEqual(rootDetail.subject, "Add a")
        XCTAssertEqual(rootDetail.body, "Body line one.\nBody line two.")
        XCTAssertEqual(rootDetail.files.map(\.path), ["a.txt"])
        XCTAssertEqual(rootDetail.files.first?.added, 3)

        do {
            _ = try await service.commitDetail(for: repository, hash: "HEAD; rm -rf")
            XCTFail("Non-hash input must be rejected")
        } catch {}
    }

    func testChangeTokenTracksRefsAndWorkingTree() async throws {
        let (path, cleanup) = try await makeRepository()
        defer { cleanup() }
        let head = try await commit(path, "base")
        let service = GitService()
        let repository = Repository(displayName: "token", path: path)

        let snapshot = await service.snapshot(for: repository, commitLimit: 10)
        let unchanged = await service.changeToken(for: repository)
        XCTAssertFalse(snapshot.changeToken.isEmpty)
        XCTAssertEqual(unchanged, snapshot.changeToken)

        try "dirty".write(toFile: path + "/file", atomically: true, encoding: .utf8)
        let dirty = await service.changeToken(for: repository)
        XCTAssertNotEqual(dirty, snapshot.changeToken)

        try FileManager.default.removeItem(atPath: path + "/file")
        try await git(path, ["update-ref", "refs/heads/another", head])
        let withBranch = await service.changeToken(for: repository)
        XCTAssertNotEqual(withBranch, snapshot.changeToken)

        let directories = await service.gitDirectories(for: repository)
        XCTAssertEqual(directories.count, 1)
        XCTAssertTrue(directories[0].hasSuffix("/.git"))
        XCTAssertEqual(directories[0], try XCTUnwrap(realpath(path + "/.git", nil).map { String(cString: $0) }))
    }

    // MARK: - Pure helpers

    func testCheckpointLabels() {
        XCTAssertEqual(CheckpointInfo.label(forRef: "refs/t3/orchestration-v2/checkpoints/ZDEyNzVlNzIyYjMx/ordinal/3"),
                       "Checkpoint #3 · T3 · ZDEyNz")
        XCTAssertEqual(CheckpointInfo.label(forRef: "refs/codex/latest"), "Checkpoint · Codex")
        XCTAssertEqual(CheckpointInfo.label(forRef: "refs/checkpoints/abcdef0123/7"), "Checkpoint #7 · abcdef")
        XCTAssertEqual(CheckpointInfo.label(forRefs: ["refs/claude/checkpoints/session99/1", "refs/claude/x"]),
                       "Checkpoint #1 · Claude · sessio +1")
        XCTAssertEqual(CheckpointInfo.label(forRefs: []), "Checkpoint")
        XCTAssertTrue(CheckpointInfo.isCheckpointRef("refs/aider/snap"))
        XCTAssertFalse(CheckpointInfo.isCheckpointRef("refs/heads/t3/feature"))
    }

    func testChangedFileKinds() {
        func kind(_ status: String) -> ChangedFile.Kind { ChangedFile(path: "f", status: status).kind }
        XCTAssertEqual(kind("??"), .untracked)
        XCTAssertEqual(kind("UU"), .conflict)
        XCTAssertEqual(kind("AA"), .conflict)
        XCTAssertEqual(kind("DU"), .conflict)
        XCTAssertEqual(kind("R "), .renamed)
        XCTAssertEqual(kind(" D"), .deleted)
        XCTAssertEqual(kind("D "), .deleted)
        XCTAssertEqual(kind("A "), .added)
        XCTAssertEqual(kind("AM"), .added)
        XCTAssertEqual(kind("M "), .staged)
        XCTAssertEqual(kind(" M"), .modified)
        XCTAssertEqual(kind("MM"), .modified)
    }

    func testNumstatParsingHandlesRenamesAndBinaries() {
        let files = CommitDetail.parseNumstat("3\t1\tplain.txt\0-\t-\timage.png\u{0}2\t0\t\0old name.txt\0new name.txt\0")
        XCTAssertEqual(files.map(\.path), ["plain.txt", "image.png", "new name.txt"])
        XCTAssertEqual(files[0].added, 3)
        XCTAssertNil(files[1].added)
        XCTAssertEqual(files[2].oldPath, "old name.txt")
        XCTAssertEqual(files[2].added, 2)
    }

    func testWatcherIgnoresObjectAndLockNoise() {
        for path in ["HEAD", "index", "packed-refs", "FETCH_HEAD", "refs/heads/feature/x", "refs/t3/a/1", "config"] {
            XCTAssertTrue(GitDirectoryWatcher.isRelevant(relativePath: path), path)
        }
        for path in ["index.lock", "refs/heads/main.lock", "objects/ab/cdef", "logs/HEAD", "hooks/pre-commit"] {
            XCTAssertFalse(GitDirectoryWatcher.isRelevant(relativePath: path), path)
        }
    }
}
