import CryptoKit
import Foundation

final class GitService {
    private let runner: GitCommandRunner

    init(runner: GitCommandRunner = GitCommandRunner()) {
        self.runner = runner
    }

    func topLevelPath(for path: String) async throws -> String {
        let result = try await runner.runGit(
            arguments: ["-C", path, "rev-parse", "--show-toplevel"],
            timeout: 4
        )
        let topLevelPath = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if topLevelPath.isEmpty {
            throw GitCommandError.nonZeroExit(["rev-parse", "--show-toplevel"], 1, "Could not resolve repository root.")
        }
        return topLevelPath
    }

    /// Reads branch, working tree and (optionally) the first history page in one pass.
    /// Skip the history when the caller is about to run a search instead.
    func snapshot(for repository: Repository, commitLimit: Int, options: HistoryOptions = HistoryOptions(),
                  includeHistory: Bool = true) async -> RepositorySnapshot {
        await withRepositoryAccess(repository) { path in
            do {
                let branchName = try await branchName(at: path)
                let status = try await statusOutput(at: path)
                let files = ChangedFile.parse(status)
                let divergence = await aheadBehind(at: path)
                let context = try await historyContext(at: path, options: options)
                var page = HistoryPage(rows: [], hasMore: false, context: context)
                if includeHistory {
                    page = try await historyPage(at: path, context: context, offset: 0, limit: commitLimit,
                                                 query: "", field: .message)
                }
                let layout = arrangeHistory(page.rows, filtered: false)

                return RepositorySnapshot(
                    repositoryID: repository.id,
                    branchName: branchName,
                    isDirty: !files.isEmpty,
                    ahead: divergence.ahead,
                    behind: divergence.behind,
                    graphText: "No commits yet.",
                    graphRows: layout.rows,
                    graphEdges: layout.edges,
                    errorMessage: nil,
                    updatedAt: Date(),
                    changedFiles: files,
                    upstream: try? await syncTarget(at: path).label,
                    checkpointCount: context.checkpointCount,
                    historyContext: context,
                    hasMoreHistory: page.hasMore,
                    changeToken: Self.changeToken(branch: branchName, head: context.headHash,
                                                  refsFingerprint: context.refsFingerprint, status: status)
                )
            } catch {
                let message = friendlyErrorMessage(error)
                return RepositorySnapshot(
                    repositoryID: repository.id,
                    branchName: "unknown",
                    isDirty: false,
                    ahead: nil,
                    behind: nil,
                    graphText: errorGraphText(path: path, reason: message),
                    graphRows: [],
                    graphEdges: [],
                    errorMessage: message,
                    updatedAt: Date()
                )
            }
        }
    }

    func summary(for repository: Repository) async -> RepositorySummary {
        await withRepositoryAccess(repository) { path in
            do {
                let branchName = try await branchName(at: path)
                let isDirty = try await isDirty(at: path)
                let divergence = await aheadBehind(at: path)

                return RepositorySummary(
                    repositoryID: repository.id,
                    branchName: branchName,
                    isDirty: isDirty,
                    ahead: divergence.ahead,
                    behind: divergence.behind,
                    errorMessage: nil,
                    updatedAt: Date()
                )
            } catch {
                return RepositorySummary(
                    repositoryID: repository.id,
                    branchName: "unknown",
                    isDirty: false,
                    ahead: nil,
                    behind: nil,
                    errorMessage: friendlyErrorMessage(error),
                    updatedAt: Date()
                )
            }
        }
    }


    func target(for repository: Repository) async throws -> SyncTarget {
        let result: Result<SyncTarget, Error> = await withRepositoryAccess(repository) { path in
            do { return .success(try await syncTarget(at: path)) }
            catch { return .failure(error) }
        }
        return try result.get()
    }

    private func syncTarget(at path: String) async throws -> SyncTarget {
        func read(_ args: [String]) async throws -> String {
            try await runner.runGit(arguments: ["-C", path] + args).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let branch = try await read(["symbolic-ref", "--quiet", "--short", "HEAD"])
        let remote = try await read(["config", "--get", "branch.\(branch).remote"])
        let ref = try await read(["config", "--get", "branch.\(branch).merge"])
        guard !remote.isEmpty, !remote.hasPrefix("-"), remote != ".",
              ref.hasPrefix("refs/heads/"), !ref.contains("\n") else {
            throw SyncError(message: "Configure a remote tracking branch in your terminal first.")
        }
        return SyncTarget(branch: branch, remote: remote, ref: ref)
    }

    func synchronize(_ action: SyncAction, repository: Repository, expected: SyncTarget) async throws {
        let result: Result<Void, Error> = await withRepositoryAccess(repository) { path in
            do {
                guard try await syncTarget(at: path) == expected else {
                    throw SyncError(message: "The branch or destination changed. Refresh and try again.")
                }
                switch action {
                case .fetch:
                    _ = try await runner.runGit(arguments: ["-C", path, "fetch", "--", expected.remote], timeout: 60)
                case .pull:
                    guard try await changedFiles(at: path).isEmpty else {
                        throw SyncError(message: "Commit or stash your changes in your editor before pulling.")
                    }
                    _ = try await runner.runGit(arguments: ["-C", path, "fetch", "--", expected.remote, expected.ref], timeout: 60)
                    guard try await syncTarget(at: path) == expected else {
                        throw SyncError(message: "The branch changed during fetch. Pull stopped.")
                    }
                    guard try await changedFiles(at: path).isEmpty else {
                        throw SyncError(message: "Working files changed during fetch. Pull stopped.")
                    }
                    _ = try await runner.runGit(arguments: ["-C", path, "-c", "merge.autostash=false", "merge", "--ff-only", "FETCH_HEAD"], timeout: 30)
                case .push:
                    _ = try await runner.runGit(arguments: ["-C", path, "-c", "push.followTags=false", "-c", "remote.\(expected.remote).mirror=false", "push", "--", expected.remote, "refs/heads/\(expected.branch):\(expected.ref)"], timeout: 60)
                }
                return .success(())
            } catch { return .failure(error) }
        }
        try result.get()
    }

    private func statusOutput(at path: String) async throws -> String {
        try await runner.runGit(arguments: ["-C", path, "status", "--porcelain=v1", "-z"], timeout: 8).stdout
    }

    private func changedFiles(at path: String) async throws -> [ChangedFile] {
        ChangedFile.parse(try await statusOutput(at: path))
    }

    private func branchName(at path: String) async throws -> String {
        let branchResult = try await runner.runGit(
            arguments: ["-C", path, "branch", "--show-current"],
            timeout: 4
        )
        let branch = branchResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !branch.isEmpty {
            return branch
        }

        do {
            let headResult = try await runner.runGit(
                arguments: ["-C", path, "rev-parse", "--short", "HEAD"],
                timeout: 4
            )
            let hash = headResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return hash.isEmpty ? "detached" : "detached@\(hash)"
        } catch {
            return "no commits"
        }
    }

    private func isDirty(at path: String) async throws -> Bool {
        let result = try await runner.runGit(
            arguments: ["-C", path, "status", "--porcelain"],
            timeout: 4
        )
        return !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func aheadBehind(at path: String) async -> (ahead: Int?, behind: Int?) {
        do {
            _ = try await runner.runGit(
                arguments: ["-C", path, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"],
                timeout: 4
            )
        } catch {
            return (nil, nil)
        }

        do {
            let result = try await runner.runGit(
                arguments: ["-C", path, "rev-list", "--left-right", "--count", "HEAD...@{u}"],
                timeout: 4
            )
            let parts = result.stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .compactMap { Int($0) }
            guard parts.count == 2 else {
                return (nil, nil)
            }
            return (parts[0], parts[1])
        } catch {
            return (nil, nil)
        }
    }


    // MARK: - History

    private static let logFormat = "--pretty=format:%H%x1f%h%x1f%D%x1f%s%x1f%an%x1f%cr%x1f%P"
    /// Only these namespaces decorate commits; classification relies on the full ref names.
    private static let decorationArguments = [
        "--decorate=full", "--decorate-refs=HEAD", "--decorate-refs=refs/heads/",
        "--decorate-refs=refs/remotes/", "--decorate-refs=refs/tags/"
    ]
    private static let checkpointScanLimit = 50_000

    /// Loads one page of history. Pass the `context` of the first page to keep later pages stable
    /// while refs move; pass nil to resolve refs afresh for `options`.
    func history(for repository: Repository, context: HistoryContext? = nil,
                 options: HistoryOptions = HistoryOptions(), offset: Int,
                 limit: Int, query: String, field: HistorySearchField) async throws -> HistoryPage {
        try await withThrowingAccess(repository) { path in
            let resolved: HistoryContext
            if let context { resolved = context } else { resolved = try await self.historyContext(at: path, options: options) }
            return try await self.historyPage(at: path, context: resolved, offset: offset, limit: limit, query: query, field: field)
        }
    }

    func arrangeHistory(_ rows: [GitGraphRow], filtered: Bool) -> (rows: [GitGraphRow], edges: [GitGraphEdge]) {
        let indexed = rows.enumerated().map { index, row in
            var row = row
            row.rowIndex = index
            return row
        }
        // Search results omit intermediate commits; do not imply that hits are adjacent.
        if filtered {
            return (indexed.map { row in
                var row = row
                row.column = row.isCheckpoint ? GitGraphRow.checkpointRailColumn : 0
                row.colorIndex = 0
                return row
            }, [])
        }
        return layoutGraphRows(indexed)
    }

    /// Resolves which commits history starts from, using an allowlist of ref namespaces.
    /// Only refs that resolve to commit objects count (checkpoint tools also store trees).
    private func historyContext(at path: String, options: HistoryOptions) async throws -> HistoryContext {
        let listing = try await runner.runGit(arguments: [
            "-C", path, "for-each-ref",
            "--format=%(objecttype)%1f%(objectname)%1f%(*objecttype)%1f%(*objectname)%1f%(refname)"
        ], timeout: 10).stdout
        let head = await commitHash(at: path, revision: "HEAD")

        var standard: Set<String> = []
        var checkpointRefs: [String: [String]] = [:]
        for line in listing.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 5 else { continue }
            let hash: String
            if fields[0] == "commit" {
                hash = fields[1]
            } else if fields[0] == "tag", fields[2] == "commit" {
                hash = fields[3]
            } else {
                continue
            }
            let ref = fields[4]
            if ref.hasPrefix("refs/heads/") || ref.hasPrefix("refs/remotes/") || ref.hasPrefix("refs/tags/") {
                standard.insert(hash)
            } else if CheckpointInfo.isCheckpointRef(ref) {
                checkpointRefs[hash, default: []].append(ref)
            }
            // Everything else (notes, stash, replace, original, bisect, prefetch, rewritten, unknown) is ignored.
        }
        if let head { standard.insert(head) }

        // Checkpoint-only commits: what checkpoint refs reach that normal history does not.
        var checkpointHashes: Set<String> = []
        if !checkpointRefs.isEmpty {
            let input = (checkpointRefs.keys.sorted() + standard.sorted().map { "^" + $0 }).joined(separator: "\n") + "\n"
            let output = try await runner.runGit(
                arguments: ["-C", path, "rev-list", "--max-count=\(Self.checkpointScanLimit)", "--stdin"],
                stdin: input, timeout: 15
            ).stdout
            checkpointHashes = Set(output.split(whereSeparator: \.isNewline).map(String.init))
        }
        checkpointRefs = checkpointRefs.filter { checkpointHashes.contains($0.key) }.mapValues { $0.sorted() }

        var roots: Set<String> = []
        switch options.scope {
        case .all:
            roots = standard
        case .current:
            if let head { roots.insert(head) }
            if let upstream = await commitHash(at: path, revision: "@{upstream}") { roots.insert(upstream) }
        }
        if options.showCheckpoints { roots.formUnion(checkpointRefs.keys) }

        return HistoryContext(
            options: options, roots: roots.sorted(), headHash: head,
            checkpointHashes: checkpointHashes, checkpointRefs: checkpointRefs,
            refsFingerprint: Self.digest(listing)
        )
    }

    private func commitHash(at path: String, revision: String) async -> String? {
        guard let result = try? await runner.runGit(
            arguments: ["-C", path, "rev-parse", "--verify", "--quiet", revision + "^{commit}"], timeout: 4
        ) else { return nil }
        let hash = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return hash.isEmpty ? nil : hash
    }

    private func historyPage(at path: String, context: HistoryContext, offset: Int, limit: Int,
                             query: String, field: HistorySearchField) async throws -> HistoryPage {
        guard !context.roots.isEmpty else { return HistoryPage(rows: [], hasMore: false, context: context) }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Roots go through stdin so thousands of refs never hit ARG_MAX.
        let rootInput = context.roots.joined(separator: "\n") + "\n"
        var args = ["-C", path, "log", "--topo-order", "--date=relative"] + Self.decorationArguments
            + [Self.logFormat, "--color=never", "--skip=\(offset)", "-n", "\(limit + 1)"]
        var stdin: String? = rootInput
        if !term.isEmpty {
            switch field {
            case .message: args += ["--fixed-strings", "--regexp-ignore-case", "--grep=" + term]
            case .author: args += ["--fixed-strings", "--regexp-ignore-case", "--author=" + term]
            case .hash:
                guard term.count >= 4, term.count <= 64,
                      term.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
                    throw SyncError(message: "Enter at least 4 hexadecimal characters of a commit hash.")
                }
                let resolved = try await runner.runGit(arguments: ["-C", path, "rev-parse", "--verify", term + "^{commit}"])
                let hash = resolved.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                guard offset == 0 else { return HistoryPage(rows: [], hasMore: false, context: context) }
                // The hash must be part of the visible history (scope and checkpoint setting).
                let outside = try await runner.runGit(
                    arguments: ["-C", path, "rev-list", "-n", "1", "--stdin"],
                    stdin: hash + "\n" + context.roots.map { "^" + $0 }.joined(separator: "\n") + "\n", timeout: 15
                ).stdout
                guard outside.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return HistoryPage(rows: [], hasMore: false, context: context)
                }
                args += ["--no-walk", hash]
                stdin = nil
            }
        }
        if stdin != nil { args.append("--stdin") }
        let output = try await runner.runGit(arguments: args, stdin: stdin, timeout: 20)
        let rows = parseGraphRows(from: output.stdout, context: context)
        return HistoryPage(rows: Array(rows.prefix(limit)), hasMore: rows.count > limit, context: context)
    }

    private func parseGraphRows(from output: String, context: HistoryContext) -> [GitGraphRow] {
        output
            .split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated()
            .compactMap { offset, line -> GitGraphRow? in
                let fields = line.split(separator: "\u{1f}", omittingEmptySubsequences: false)
                guard fields.count >= 7 else {
                    return nil
                }
                let fullHash = String(fields[0])
                var checkpoint: CheckpointInfo?
                if context.checkpointHashes.contains(fullHash) {
                    let refs = context.checkpointRefs[fullHash] ?? []
                    checkpoint = CheckpointInfo(label: CheckpointInfo.label(forRefs: refs), refNames: refs)
                }
                return GitGraphRow(
                    rowIndex: offset,
                    fullHash: fullHash,
                    shortHash: String(fields[1]),
                    subject: String(fields[3]),
                    authorName: String(fields[4]),
                    relativeDate: String(fields[5]),
                    parents: String(fields[6]).split(separator: " ").map(String.init),
                    decorations: GitDecoration.parse(fullDecorations: String(fields[2])),
                    column: 0,
                    colorIndex: 0,
                    checkpoint: checkpoint
                )
            }
    }

    private func layoutGraphRows(_ inputRows: [GitGraphRow]) -> (rows: [GitGraphRow], edges: [GitGraphEdge]) {
        guard !inputRows.isEmpty else {
            return ([], [])
        }

        var rows = inputRows
        let hashToRow = Dictionary(rows.map { ($0.fullHash, $0.rowIndex) }, uniquingKeysWith: { first, _ in first })
        let rowByHash = Dictionary(rows.map { ($0.fullHash, $0) }, uniquingKeysWith: { first, _ in first })
        let mainLine = mainLineHashes(in: rows, rowByHash: rowByHash)

        // Lane 0 belongs to the main line (HEAD's first-parent chain) from the very first row,
        // so newer tips listed above HEAD can never push HEAD out of it.
        var lanes: [String?] = [mainLineStart(in: rows)?.fullHash]
        var laneTokens: [Int?] = [0]
        var nextToken = 1
        var hashToColumn: [String: Int] = [:]
        var hashToColorIndex: [String: Int] = [:]

        func claimLane(for hash: String, lanes: inout [String?], tokens: inout [Int?], nextToken: inout Int) -> Int {
            if let free = lanes.firstIndex(where: { $0 == nil }) {
                lanes[free] = hash
                tokens[free] = nextToken
                nextToken += 1
                return free
            }
            lanes.append(hash)
            tokens.append(nextToken)
            nextToken += 1
            return lanes.count - 1
        }

        for index in rows.indices {
            let commit = rows[index]

            // Checkpoints live on their own rail and never take a lane from real history.
            if commit.isCheckpoint {
                rows[index].column = GitGraphRow.checkpointRailColumn
                rows[index].colorIndex = 0
                hashToColumn[commit.fullHash] = GitGraphRow.checkpointRailColumn
                hashToColorIndex[commit.fullHash] = 0
                continue
            }

            let column: Int
            if mainLine.contains(commit.fullHash) {
                column = 0
                lanes[0] = commit.fullHash
                laneTokens[0] = 0
            } else if let existing = lanes.firstIndex(where: { $0 == commit.fullHash }) {
                column = existing
            } else {
                column = claimLane(for: commit.fullHash, lanes: &lanes, tokens: &laneTokens, nextToken: &nextToken)
            }
            // Other children were waiting for this commit in their own lanes; release those.
            for other in lanes.indices where other != column && lanes[other] == commit.fullHash {
                lanes[other] = nil
                laneTokens[other] = nil
            }

            let token = laneTokens[column] ?? 0
            rows[index].column = column
            rows[index].colorIndex = token
            hashToColumn[commit.fullHash] = column
            hashToColorIndex[commit.fullHash] = token

            guard let firstParent = commit.parents.first else {
                lanes[column] = nil
                laneTokens[column] = nil
                continue
            }
            if column != 0, lanes.contains(firstParent) {
                // The parent already has a lane (e.g. the main line); this branch ends by joining it.
                lanes[column] = nil
                laneTokens[column] = nil
            } else {
                lanes[column] = firstParent
            }

            for parentHash in commit.parents.dropFirst() where !lanes.contains(parentHash) {
                _ = claimLane(for: parentHash, lanes: &lanes, tokens: &laneTokens, nextToken: &nextToken)
            }
        }

        var edges: [GitGraphEdge] = []
        for commit in rows {
            let fromColumn = hashToColumn[commit.fullHash] ?? 0
            let fromColorIndex = hashToColorIndex[commit.fullHash] ?? 0
            let fromRow = hashToRow[commit.fullHash] ?? commit.rowIndex

            for (parentIndex, parentHash) in commit.parents.enumerated() {
                guard let parentRow = hashToRow[parentHash], parentRow > fromRow else {
                    continue
                }

                let toColumn = hashToColumn[parentHash] ?? fromColumn
                let edgeType: GitGraphEdge.EdgeType
                if fromColumn == toColumn {
                    edgeType = .linear
                } else if parentIndex == 0 || commit.isCheckpoint {
                    edgeType = .branch
                } else {
                    edgeType = .merge
                }

                edges.append(
                    GitGraphEdge(
                        fromHash: commit.fullHash,
                        toHash: parentHash,
                        fromColumn: fromColumn,
                        toColumn: toColumn,
                        fromRow: fromRow,
                        toRow: parentRow,
                        colorIndex: parentIndex == 0 ? fromColorIndex : (hashToColorIndex[parentHash] ?? fromColorIndex),
                        edgeType: edgeType,
                        isCheckpoint: commit.isCheckpoint
                    )
                )
            }
        }

        return (rows, edges)
    }

    /// HEAD anchors the main line even when newer commits (other branches, checkpoints) are listed above it.
    private func mainLineStart(in rows: [GitGraphRow]) -> GitGraphRow? {
        rows.first(where: \.isHead) ?? rows.first(where: { !$0.isCheckpoint }) ?? rows.first
    }

    private func mainLineHashes(in rows: [GitGraphRow], rowByHash: [String: GitGraphRow]) -> Set<String> {
        var hashes: Set<String> = []
        var current: GitGraphRow? = mainLineStart(in: rows)
        while let commit = current, hashes.insert(commit.fullHash).inserted {
            guard let firstParent = commit.parents.first else {
                break
            }
            current = rowByHash[firstParent]
        }
        return hashes
    }

    // MARK: - Commit detail

    /// Read-only details for one commit: full message, author, parents and per-file line counts.
    func commitDetail(for repository: Repository, hash: String) async throws -> CommitDetail {
        guard hash.count >= 4, hash.count <= 64, hash.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
            throw SyncError(message: "Invalid commit hash.")
        }
        return try await withThrowingAccess(repository) { path in
            let revision = hash + "^{commit}"
            let meta = try await self.runner.runGit(arguments: [
                "-C", path, "show", "-s", "--color=never", "--date=format:%Y-%m-%d %H:%M",
                "--format=%H%x1f%h%x1f%an%x1f%ae%x1f%ad%x1f%ar%x1f%P%x1f%B", revision
            ], timeout: 10).stdout
            let fields = meta.split(separator: "\u{1f}", maxSplits: 7, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 8 else { throw SyncError(message: "Could not read commit \(hash).") }
            // Merges are compared with their first parent so they list files like any other commit.
            let stat = try await self.runner.runGit(arguments: [
                "-C", path, "show", "--color=never", "--format=", "--numstat", "-z", "-M",
                "--diff-merges=first-parent", revision
            ], timeout: 20).stdout
            return CommitDetail(
                fullHash: fields[0], shortHash: fields[1], authorName: fields[2], authorEmail: fields[3],
                date: fields[4], relativeDate: fields[5],
                parents: fields[6].split(separator: " ").map(String.init),
                message: fields[7].trimmingCharacters(in: .whitespacesAndNewlines),
                files: CommitDetail.parseNumstat(stat)
            )
        }
    }

    // MARK: - Change detection

    /// Directories whose contents change when HEAD, the index or refs move (worktrees have two).
    func gitDirectories(for repository: Repository) async -> [String] {
        await withRepositoryAccess(repository) { path in
            var directories: [String] = []
            for flag in ["--absolute-git-dir", "--git-common-dir"] {
                guard let output = try? await runner.runGit(arguments: ["-C", path, "rev-parse", flag], timeout: 4).stdout
                    .trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty else { continue }
                let url = output.hasPrefix("/") ? URL(fileURLWithPath: output)
                    : URL(fileURLWithPath: path).appendingPathComponent(output)
                // FSEvents reports canonical paths (/private/var/…); realpath matches them, URL resolution does not.
                let resolved = realpath(url.path, nil).map { pointer -> String in
                    defer { free(pointer) }
                    return String(cString: pointer)
                } ?? url.standardizedFileURL.path
                if !directories.contains(resolved) { directories.append(resolved) }
            }
            return directories
        }
    }

    /// Cheap fingerprint matching `RepositorySnapshot.changeToken`; nil when the repository cannot be read.
    func changeToken(for repository: Repository) async -> String? {
        await withRepositoryAccess(repository) { path in
            guard let branch = try? await branchName(at: path),
                  let status = try? await statusOutput(at: path),
                  let refs = try? await runner.runGit(arguments: [
                      "-C", path, "for-each-ref",
                      "--format=%(objecttype)%1f%(objectname)%1f%(*objecttype)%1f%(*objectname)%1f%(refname)"
                  ], timeout: 10).stdout else { return nil }
            let head = await commitHash(at: path, revision: "HEAD")
            return Self.changeToken(branch: branch, head: head, refsFingerprint: Self.digest(refs), status: status)
        }
    }

    private static func changeToken(branch: String, head: String?, refsFingerprint: String, status: String) -> String {
        digest([branch, head ?? "", refsFingerprint, status].joined(separator: "\u{1e}"))
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func withThrowingAccess<T>(
        _ repository: Repository,
        operation: (String) async throws -> T
    ) async throws -> T {
        let result: Result<T, Error> = await withRepositoryAccess(repository) { path in
            do { return .success(try await operation(path)) } catch { return .failure(error) }
        }
        return try result.get()
    }

    private func withRepositoryAccess<T>(
        _ repository: Repository,
        operation: (String) async -> T
    ) async -> T {
        var didStartAccess = false
        var resolvedURL: URL?

        if let bookmarkData = repository.bookmarkData {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                resolvedURL = url
                didStartAccess = url.startAccessingSecurityScopedResource()
            }
        }

        let path = resolvedURL?.path ?? repository.path
        let result = await operation(path)

        if didStartAccess {
            resolvedURL?.stopAccessingSecurityScopedResource()
        }

        return result
    }

    private func friendlyErrorMessage(_ error: Error) -> String {
        if let localizedError = error as? LocalizedError,
           let description = localizedError.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    private func errorGraphText(path: String, reason: String) -> String {
        """
        Could not read repository.

        \(path)

        Reason:
        \(reason)
        """
    }
}
