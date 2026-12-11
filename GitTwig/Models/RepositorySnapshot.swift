import Foundation

struct RepositorySnapshot: Equatable {
    var repositoryID: UUID
    var branchName: String
    var isDirty: Bool
    var ahead: Int?
    var behind: Int?
    var graphText: String
    var graphRows: [GitGraphRow]
    var graphEdges: [GitGraphEdge]
    var errorMessage: String?
    var updatedAt: Date

    var changedFiles: [ChangedFile] = []
    var upstream: String? = nil

    /// Commits that only checkpoint refs reach (what the Checkpoints toggle adds).
    var checkpointCount: Int = 0
    var historyContext: HistoryContext? = nil
    var hasMoreHistory: Bool = false
    /// Fingerprint of HEAD, refs and working tree status; used to detect outside changes.
    var changeToken: String = ""

    var statusText: String {
        if errorMessage != nil {
            return "!"
        }

        var text = ""
        if let ahead, ahead > 0 {
            text += "\u{2191}\(ahead)"
        }
        if let behind, behind > 0 {
            text += "\u{2193}\(behind)"
        }
        if isDirty {
            text += "*"
        }

        return text.isEmpty ? "\u{2713}" : text
    }
}

struct GitGraphRow: Identifiable, Equatable {
    var id: String { fullHash }

    var rowIndex: Int
    var fullHash: String
    var shortHash: String
    var subject: String
    var authorName: String
    var relativeDate: String
    var parents: [String]
    var decorations: [GitDecoration]
    var column: Int
    var colorIndex: Int
    var checkpoint: CheckpointInfo? = nil

    /// Column value for rows drawn on the dedicated checkpoint rail (right of all lanes).
    static let checkpointRailColumn = -1

    var isHead: Bool {
        decorations.contains { $0.kind == .head }
    }

    var isCheckpoint: Bool { checkpoint != nil }
}

/// Display metadata for a commit that is only reachable from AI checkpoint refs.
struct CheckpointInfo: Equatable {
    /// Human label, e.g. "Checkpoint #3 · T3 · ZDEyNz".
    var label: String
    /// Full ref names pointing at this commit (empty for ancestors of a checkpoint tip).
    var refNames: [String]

    static let refPrefixes: [(prefix: String, tool: String)] = [
        ("refs/t3/", "T3"), ("refs/codex/", "Codex"), ("refs/claude/", "Claude"),
        ("refs/cursor/", "Cursor"), ("refs/aider/", "Aider"), ("refs/gemini/", "Gemini"),
        ("refs/opencode/", "OpenCode"), ("refs/copilot/", "Copilot"), ("refs/windsurf/", "Windsurf"),
        ("refs/checkpoints/", ""), ("refs/checkpoint/", "")
    ]

    static func isCheckpointRef(_ refName: String) -> Bool {
        refPrefixes.contains { refName.hasPrefix($0.prefix) }
    }

    /// "refs/t3/orchestration-v2/checkpoints/ZDEyNzVl…/ordinal/3" → "Checkpoint #3 · T3 · ZDEyNz"
    static func label(forRef refName: String) -> String {
        let tool = refPrefixes.first { refName.hasPrefix($0.prefix) }?.tool ?? ""
        let parts = refName.split(separator: "/").map(String.init)
        var label = "Checkpoint"
        var numberIndex: Int?
        if let last = parts.last, parts.count > 2, last.count <= 6, last.allSatisfy(\.isNumber) {
            label += " #\(last)"
            numberIndex = parts.count - 1
        }
        if !tool.isEmpty { label += " · \(tool)" }
        if let marker = parts.lastIndex(where: { $0 == "checkpoints" || $0 == "checkpoint" }),
           marker + 1 < parts.count, marker + 1 != numberIndex {
            label += " · \(parts[marker + 1].prefix(6))"
        }
        return label
    }

    static func label(forRefs refNames: [String]) -> String {
        guard let first = refNames.first else { return "Checkpoint" }
        let label = label(forRef: first)
        return refNames.count > 1 ? "\(label) +\(refNames.count - 1)" : label
    }
}

struct GitGraphEdge: Identifiable, Equatable {
    enum EdgeType: Equatable {
        case linear
        case branch
        case merge
    }

    var id: String { "\(fromHash)-\(toHash)-\(fromRow)-\(toRow)" }
    var fromHash: String
    var toHash: String
    var fromColumn: Int
    var toColumn: Int
    var fromRow: Int
    var toRow: Int
    var colorIndex: Int
    var edgeType: EdgeType
    /// Edges leaving a checkpoint row are drawn dashed and muted.
    var isCheckpoint: Bool = false
}

struct GitDecoration: Identifiable, Equatable {
    enum Kind: String {
        case head
        case localBranch
        case remoteBranch
        case tag
        case other
    }

    var id: String { "\(kind.rawValue):\(text)" }
    var text: String
    var kind: Kind
    /// The branch HEAD is attached to.
    var isCurrentBranch: Bool = false

    /// Parses `%D` produced with `--decorate=full`, classifying by ref namespace
    /// (never by "contains a slash", which mislabels branches like `feature/foo`).
    static func parse(fullDecorations raw: String) -> [GitDecoration] {
        var result: [GitDecoration] = []
        for rawPart in raw.components(separatedBy: ", ") {
            var part = rawPart.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { continue }
            var isCurrent = false
            if part == "HEAD" {
                result.append(GitDecoration(text: "HEAD", kind: .head))
                continue
            }
            if part.hasPrefix("HEAD -> ") {
                result.append(GitDecoration(text: "HEAD", kind: .head))
                part = String(part.dropFirst("HEAD -> ".count))
                isCurrent = true
            } else if let arrow = part.range(of: " -> ") {
                // Symbolic refs such as refs/remotes/origin/HEAD -> …; the target is listed separately.
                part = String(part[..<arrow.lowerBound])
            }
            if part.hasPrefix("tag: ") { part = String(part.dropFirst("tag: ".count)) }
            guard var decoration = decoration(forFullRef: part) else { continue }
            decoration.isCurrentBranch = isCurrent
            if !result.contains(where: { $0.id == decoration.id }) { result.append(decoration) }
        }
        return result
    }

    static func decoration(forFullRef ref: String) -> GitDecoration? {
        if ref.hasPrefix("refs/heads/") {
            return GitDecoration(text: String(ref.dropFirst("refs/heads/".count)), kind: .localBranch)
        }
        if ref.hasPrefix("refs/remotes/") {
            let name = String(ref.dropFirst("refs/remotes/".count))
            // origin/HEAD only mirrors the remote's default branch; it is noise in the graph.
            return name.hasSuffix("/HEAD") ? nil : GitDecoration(text: name, kind: .remoteBranch)
        }
        if ref.hasPrefix("refs/tags/") {
            return GitDecoration(text: String(ref.dropFirst("refs/tags/".count)), kind: .tag)
        }
        return GitDecoration(text: ref, kind: .other)
    }
}

/// A decoration as shown in the graph: `main` + `origin/main` on one commit collapse into `main ☁`.
struct DecorationPill: Identifiable, Equatable {
    var id: String { "\(kind.rawValue):\(text)" }
    var text: String
    var kind: GitDecoration.Kind
    var isCurrentBranch: Bool = false
    /// Remote names whose same-named branch sits on this commit too.
    var syncedRemotes: [String] = []

    var tooltip: String {
        syncedRemotes.isEmpty ? text : ([text] + syncedRemotes.map { "\($0)/\(text)" }).joined(separator: " · ")
    }

    static func pills(for decorations: [GitDecoration]) -> [DecorationPill] {
        let locals = decorations.filter { $0.kind == .localBranch }
        var merged: Set<String> = []
        var localPills: [DecorationPill] = locals.map { local in
            // "origin/main" matches local "main"; "origin/alice/main" is a different branch.
            let remotes = decorations.filter { remote in
                guard remote.kind == .remoteBranch, let slash = remote.text.firstIndex(of: "/") else { return false }
                return remote.text[remote.text.index(after: slash)...] == local.text
            }
            remotes.forEach { merged.insert($0.id) }
            return DecorationPill(
                text: local.text, kind: .localBranch, isCurrentBranch: local.isCurrentBranch,
                syncedRemotes: remotes.map { String($0.text.dropLast(local.text.count + 1)) }
            )
        }
        localPills.sort { $0.isCurrentBranch && !$1.isCurrentBranch }
        var pills: [DecorationPill] = []
        // A detached HEAD has no branch pill to carry the "you are here" styling.
        if decorations.contains(where: { $0.kind == .head }), !locals.contains(where: \.isCurrentBranch) {
            pills.append(DecorationPill(text: "HEAD", kind: .head))
        }
        pills += localPills
        for kind in [GitDecoration.Kind.remoteBranch, .tag, .other] {
            pills += decorations.filter { $0.kind == kind && !merged.contains($0.id) }
                .map { DecorationPill(text: $0.text, kind: kind) }
        }
        return pills
    }
}

struct RepositorySummary: Equatable {
    var repositoryID: UUID
    var branchName: String
    var isDirty: Bool
    var ahead: Int?
    var behind: Int?
    var errorMessage: String?
    var updatedAt: Date

    var statusText: String {
        if errorMessage != nil {
            return "!"
        }

        var text = ""
        if let ahead, ahead > 0 {
            text += "\u{2191}\(ahead)"
        }
        if let behind, behind > 0 {
            text += "\u{2193}\(behind)"
        }
        if isDirty {
            text += "*"
        }

        return text.isEmpty ? "\u{2713}" : text
    }
}

struct ChangedFile: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case conflict = "Conflict", staged = "Staged", added = "Added", modified = "Modified"
        case deleted = "Deleted", renamed = "Renamed", untracked = "Untracked"
    }

    var id: String { path }
    var path: String
    var status: String

    /// Plain-language reading of the two-letter porcelain status.
    var kind: Kind {
        let chars = Array(status)
        let x = chars.first ?? " ", y = chars.count > 1 ? chars[1] : " "
        if status == "??" { return .untracked }
        if x == "U" || y == "U" || status == "AA" || status == "DD" { return .conflict }
        if x == "R" || y == "R" || x == "C" { return .renamed }
        if x == "D" || y == "D" { return .deleted }
        if x == "A" { return .added }
        if x != " " && y == " " { return .staged }
        return .modified
    }

    static func parse(_ output: String) -> [ChangedFile] {
        let records = output.split(separator: "\0", omittingEmptySubsequences: true)
        var files: [ChangedFile] = []
        var index = 0
        while index < records.count {
            let record = String(records[index])
            index += 1
            guard record.count >= 4 else { continue }
            let status = String(record.prefix(2))
            files.append(ChangedFile(path: String(record.dropFirst(3)), status: status))
            if status.contains("R") || status.contains("C") { index += 1 }
        }
        return files
    }
}

enum SyncAction: String, Identifiable {
    case fetch = "Fetch", pull = "Pull", push = "Push"
    var id: String { rawValue }
}

struct SyncTarget: Equatable {
    var branch: String
    var remote: String
    var ref: String
    var label: String { "\(remote)/\(ref.replacingOccurrences(of: "refs/heads/", with: ""))" }
}

struct SyncError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

enum HistorySearchField: String, CaseIterable {
    case message = "Message", author = "Author", hash = "Hash"
}

struct HistoryOptions: Equatable {
    var scope: HistoryScope = .all
    var showCheckpoints = false
}

/// Refs resolved once per history load and frozen across pages so paging stays stable.
struct HistoryContext: Equatable {
    var options: HistoryOptions
    /// Commit hashes `git log` starts from.
    var roots: [String]
    var headHash: String?
    /// Checkpoint-only commits (reachable from checkpoint refs, not from HEAD/branches/tags).
    var checkpointHashes: Set<String>
    /// Checkpoint ref names by commit hash.
    var checkpointRefs: [String: [String]]
    /// Raw ref listing, part of the change fingerprint.
    var refsFingerprint: String

    var checkpointCount: Int { checkpointHashes.count }

    static func empty(_ options: HistoryOptions) -> HistoryContext {
        HistoryContext(options: options, roots: [], headHash: nil, checkpointHashes: [],
                       checkpointRefs: [:], refsFingerprint: "")
    }
}

struct HistoryPage {
    var rows: [GitGraphRow]
    var hasMore: Bool
    var context: HistoryContext
}

struct CommitDetail: Equatable {
    struct FileChange: Identifiable, Equatable {
        var id: String { path }
        var path: String
        var oldPath: String?
        /// nil for binary files.
        var added: Int?
        var deleted: Int?
    }

    var fullHash: String
    var shortHash: String
    var authorName: String
    var authorEmail: String
    var date: String
    var relativeDate: String
    var parents: [String]
    var message: String
    var files: [FileChange]

    var subject: String { message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "" }
    var body: String {
        let parts = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }
    var totalAdded: Int { files.compactMap(\.added).reduce(0, +) }
    var totalDeleted: Int { files.compactMap(\.deleted).reduce(0, +) }

    /// Parses `git show --numstat -z` records ("A\tD\tpath\0", renames as "A\tD\t\0old\0new\0").
    static func parseNumstat(_ output: String) -> [FileChange] {
        let records = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var files: [FileChange] = []
        var index = 0
        while index < records.count {
            let record = records[index].drop(while: { $0 == "\n" })
            index += 1
            let fields = record.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { continue }
            var path = String(fields[2]), oldPath: String?
            if path.isEmpty, index + 1 < records.count {
                oldPath = records[index]
                path = records[index + 1]
                index += 2
            }
            files.append(FileChange(path: path, oldPath: oldPath, added: Int(fields[0]), deleted: Int(fields[1])))
        }
        return files
    }
}
