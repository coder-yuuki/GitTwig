import Foundation

enum HistoryScope: String, Codable, CaseIterable, Equatable {
    case all = "All"
    case current = "Current"
}

struct AppSettings: Codable, Equatable {
    var repositories: [Repository]
    var selectedRepositoryID: UUID?
    var commitLimit: Int
    var showCheckpoints: Bool
    var historyScope: HistoryScope

    static let defaultCommitLimit = 40

    init(
        repositories: [Repository] = [],
        selectedRepositoryID: UUID? = nil,
        commitLimit: Int = AppSettings.defaultCommitLimit,
        showCheckpoints: Bool = false,
        historyScope: HistoryScope = .all
    ) {
        self.repositories = repositories
        self.selectedRepositoryID = selectedRepositoryID
        self.commitLimit = commitLimit
        self.showCheckpoints = showCheckpoints
        self.historyScope = historyScope
    }

    /// Every key is optional so settings written by older (or newer) versions never
    /// fail to decode — a failure would wipe the saved repositories and bookmarks.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repositories = (try? container.decodeIfPresent([Repository].self, forKey: .repositories)) ?? []
        selectedRepositoryID = (try? container.decodeIfPresent(UUID.self, forKey: .selectedRepositoryID)) ?? nil
        commitLimit = (try? container.decodeIfPresent(Int.self, forKey: .commitLimit)) ?? Self.defaultCommitLimit
        showCheckpoints = (try? container.decodeIfPresent(Bool.self, forKey: .showCheckpoints)) ?? false
        historyScope = (try? container.decodeIfPresent(HistoryScope.self, forKey: .historyScope)) ?? .all
    }

    static var `default`: AppSettings { AppSettings() }
}
