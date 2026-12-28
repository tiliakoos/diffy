import Combine
import DiffyCore
import Foundation

enum GroupRemovalMode {
    case dissolveIntoStandalone
    case deleteRepos
}

enum RepositoryDestination {
    case existingGroup(UUID)
    case newGroup
}

/// A store operation that couldn't run, with the message to show.
struct StoreError: LocalizedError, Equatable {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

struct CommitHistoryState: Equatable {
    var requestID: UUID
    var limit: Int
    var commits: [RecentCommitSummary]
    var isLoading: Bool
    var errorMessage: String?
    /// Set on successful load only, so failed loads retry on the next popover open.
    var fetchedAt: Date?
}

struct CommitDetailsState: Equatable {
    var requestID: UUID
    var sha: String
    var files: [HistoricalChangedFile]
    var isLoading: Bool
    var errorMessage: String?
}

@MainActor
final class DiffyStore: ObservableObject {
    @Published private(set) var groups: [RepositoryGroup] = []
    @Published private(set) var repositories: [RepositoryConfig] = []
    /// Other computers whose repositories are shown, and whether each can be reached.
    @Published var machines: [Machine] = []
    @Published var machineStates: [UUID: MachineState] = [:]
    @Published private(set) var summaries: [UUID: RepoDiffSummary] = [:]
    @Published private(set) var commitHistories: [UUID: CommitHistoryState] = [:]
    @Published private(set) var commitDetails: [UUID: CommitDetailsState] = [:]
    /// Latest porcelain output keyed by parent (user-added) repo UUID. Transient — not persisted.
    /// Read by the UI via `isGitMainWorktree(repositoryID:)`.
    @Published private(set) var lastWorktreeEntries: [UUID: [WorktreeEntry]] = [:]
    @Published private(set) var lastAddError: String?
    @Published private(set) var lastPersistenceError: String?
    @Published private(set) var lastWorktreeRemovalError: String?
    @Published private(set) var lastWorktreeRemovalRepositoryID: UUID?
    @Published private(set) var lastEditorError: String?

    private let gitClient: GitClient
    private let worktreeMutator = GitWorktreeMutator()
    private var watchers: [UUID: RepositoryWatcher] = [:]
    var links: [UUID: MachineLink] = [:]
    /// Replaces ssh in tests.
    var machineCommand: (executable: String, arguments: [String])?
    private var refreshRequestIDs: [UUID: UUID] = [:]
    /// Rows whose `origin` was read since launch. One without an origin is asked again each time.
    private var originsRead: Set<UUID> = []
    private var pollingTask: Task<Void, Never>?
    private let storageURL: URL

    init(storageURL: URL? = nil, gitClient: GitClient = GitClient()) {
        self.storageURL = storageURL ?? Self.defaultStorageURL()
        self.gitClient = gitClient
    }

    func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            lastPersistenceError = nil
            return
        }

        let state: StoredState
        do {
            state = try StoredStateMigration.decode(Data(contentsOf: storageURL))
        } catch {
            lastPersistenceError = "Failed to load saved repositories: \(error.localizedDescription)"
            return
        }
        lastPersistenceError = nil
        groups = state.groups
        repositories = state.repositories
        machines = state.machines ?? []
        if normalizeRepositoryRows() {
            save()
        }
    }

    func save() {
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let state = StoredState(groups: groups, repositories: repositories, machines: machines)
            let data = try JSONEncoder().encode(state)
            try data.write(to: storageURL, options: .atomic)
            lastPersistenceError = nil
        } catch {
            lastPersistenceError = "Failed to save repositories: \(error.localizedDescription)"
        }
        // Every change of rows ends here.
        syncWatches()
    }

    func start() {
        if normalizeRepositoryRows() {
            save()
        }
        rebuildWatchers()
        startMachines()
        refreshAll()
        pollingTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    break
                }
                tick += 1
                self?.pollTick(tick)
            }
        }
    }

    /// Polling is a fallback, not the primary refresh path (FSEvents is). Every tick (10s)
    /// refreshes only repos without a live watcher; every 6th tick (60s) sweeps everything
    /// as a safety net for watchers that started but silently died.
    func pollTick(_ tick: Int) {
        if tick.isMultiple(of: 6) {
            links.values.forEach { $0.keepAlive() }
            refreshAll()
        } else {
            for repository in repositories where !isWatched(repository) {
                refresh(repository)
            }
        }
    }

    private func isWatched(_ repository: RepositoryConfig) -> Bool {
        repository.machineID.map { machineStates[$0]?.isLive == true } ?? (watchers[repository.id] != nil)
    }

    /// Defensive cleanup for auto-managed rows whose parent relationship or path identity
    /// is already invalid in persisted state.
    private func normalizeRepositoryRows() -> Bool {
        let byID = Dictionary(repositories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var idsToRemove = Set<UUID>()

        for repo in repositories where repo.isAutoManaged {
            guard let parentID = repo.parentRepositoryID,
                  let parent = byID[parentID],
                  !parent.isAutoManaged
            else {
                idsToRemove.insert(repo.id)
                continue
            }
        }

        let duplicateCandidates = repositories.filter { !idsToRemove.contains($0.id) }
        idsToRemove.formUnion(WorktreeInventoryPolicy.duplicateRepositoryIDsToRemove(repositories: duplicateCandidates))

        guard !idsToRemove.isEmpty else { return false }
        for id in idsToRemove {
            tearDownRow(id: id)
            lastWorktreeEntries.removeValue(forKey: id)
        }
        return true
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        refreshRequestIDs.removeAll()
        watchers.values.forEach { $0.stop() }
        watchers.removeAll()
        links.values.forEach { $0.disconnect() }
        links.removeAll()
    }

    // MARK: - Repositories

    func addRepository(path: String, on machineID: UUID? = nil, destination: RepositoryDestination) {
        do {
            // A path on another machine comes from that machine, already checked.
            try insertRepository(path: path, on: machineID, destination: destination, validated: machineID != nil)
        } catch {
            lastAddError = error.localizedDescription
        }
    }

    /// Add a repository, or track an already-discovered worktree at `path` separately. Throws
    /// instead of setting `lastAddError`, so a CLI failure never shows in the window.
    /// `newGroupName` names the group `.newGroup` creates (default: the folder name);
    /// `validated` skips the git check when the caller already ran it off the main actor.
    @discardableResult
    func insertRepository(
        path: String,
        on machineID: UUID? = nil,
        destination: RepositoryDestination,
        newGroupName: String? = nil,
        displayName: String? = nil,
        validated: Bool = false
    ) throws -> RepositoryConfig {
        let url = URL(fileURLWithPath: path)
        let location = locationKey(url.path, on: machineID)

        if let existing = repositories.first(where: { $0.locationKey == location }) {
            guard existing.isAutoManaged else {
                throw StoreError("This path is already tracked.")
            }
            let groupID = try destinationGroupID(for: destination, name: newGroupName ?? url.lastPathComponent)
            promoteAutoManagedRepository(
                existing,
                toPath: url.path,
                displayName: displayName ?? existing.displayName,
                groupID: groupID
            )
            return repositories.first { $0.id == existing.id } ?? existing
        }

        if !validated {
            try gitClient.validateRepository(path: url.path)
        }

        let groupID = try destinationGroupID(for: destination, name: newGroupName ?? url.lastPathComponent)

        let config = RepositoryConfig(
            displayName: displayName ?? url.lastPathComponent,
            path: url.path,
            machineID: machineID,
            groupID: groupID
        )
        repositories.append(config)
        lastAddError = nil
        save()
        seedRow(config)
        return config
    }

    private func destinationGroupID(for destination: RepositoryDestination, name: String) throws -> UUID {
        switch destination {
        case .existingGroup(let id):
            guard groups.contains(where: { $0.id == id }) else {
                throw StoreError("The selected group no longer exists.")
            }
            return id
        case .newGroup:
            let group = RepositoryGroup(name: name)
            groups.append(group)
            return group.id
        }
    }

    private func promoteAutoManagedRepository(
        _ repository: RepositoryConfig,
        toPath path: String,
        displayName: String,
        groupID: UUID
    ) {
        guard let index = repositories.firstIndex(where: { $0.id == repository.id }) else { return }
        let oldParentID = repositories[index].parentRepositoryID

        repositories[index].displayName = displayName
        repositories[index].path = path
        repositories[index].origin = repositories.first { $0.id == oldParentID }?.origin
        repositories[index].groupID = groupID
        repositories[index].parentRepositoryID = nil
        repositories[index].isAutoManaged = false
        updateSummaryRepository(repositories[index])

        for childIndex in repositories.indices where repositories[childIndex].parentRepositoryID == repository.id {
            repositories[childIndex].groupID = groupID
            updateSummaryRepository(repositories[childIndex])
        }

        restartWatcher(for: repositories[index])
        lastAddError = nil
        save()
        refresh(repositoryID: repository.id)
        if let oldParentID {
            refresh(repositoryID: oldParentID)
        }
    }

    func clearAddError() {
        lastAddError = nil
    }

    /// Turn an auto-discovered worktree into a row the user owns, keeping its name (the branch).
    func trackWorktreeSeparately(repositoryID: UUID, destination: RepositoryDestination) {
        do {
            try promoteWorktree(repositoryID: repositoryID, destination: destination)
        } catch {
            lastAddError = error.localizedDescription
        }
    }

    @discardableResult
    func promoteWorktree(repositoryID: UUID, destination: RepositoryDestination, newGroupName: String? = nil) throws -> RepositoryConfig {
        guard let repository = repositories.first(where: { $0.id == repositoryID }), repository.isAutoManaged else {
            throw StoreError("Only a discovered worktree can be tracked separately.")
        }
        let groupID = try destinationGroupID(for: destination, name: newGroupName ?? repository.displayName)
        // Beside the project it came from, it would go straight back among its checkouts.
        if groupID == repository.groupID, let index = repositories.firstIndex(where: { $0.id == repositoryID }) {
            repositories[index].isKeptSeparate = true
        }
        promoteAutoManagedRepository(
            repository,
            toPath: repository.path,
            displayName: repository.displayName,
            groupID: groupID
        )
        return repositories.first { $0.id == repositoryID } ?? repository
    }

    /// Stop showing an auto-discovered worktree without touching it on disk. The dismissal is
    /// stored on the row that listed it, so later refreshes don't rediscover it.
    func dismissWorktree(repositoryID: UUID) {
        guard let child = repositories.first(where: { $0.id == repositoryID }),
              child.isAutoManaged,
              let parentID = child.parentRepositoryID,
              let parentIndex = repositories.firstIndex(where: { $0.id == parentID })
        else { return }

        let entry = worktreeEntry(for: child, in: lastWorktreeEntries[parentID])
        let branch = entry?.branch ?? summaries[repositoryID]?.branch
        let dismissal = DismissedWorktree(path: child.path, branch: branch?.branchName)

        if !repositories[parentIndex].dismissedWorktrees.contains(dismissal) {
            repositories[parentIndex].dismissedWorktrees.append(dismissal)
        }
        tearDownRow(id: repositoryID)
        save()
    }

    private nonisolated func worktreeEntry(for repository: RepositoryConfig, in entries: [WorktreeEntry]?) -> WorktreeEntry? {
        entries?.first { locationKey($0.path, on: repository.machineID) == repository.locationKey }
    }

    /// Show a dismissed worktree again; the next refresh of its family rediscovers it.
    func restoreWorktree(_ dismissal: DismissedWorktree, from repositoryID: UUID) {
        guard let index = repositories.firstIndex(where: { $0.id == repositoryID }),
              repositories[index].dismissedWorktrees.contains(dismissal)
        else { return }
        repositories[index].dismissedWorktrees.removeAll { $0 == dismissal }
        save()
        refresh(repositoryID: repositoryID)
    }

    /// Rename a user-added row. Auto-discovered rows are always named after their branch.
    func renameRepository(_ repositoryID: UUID, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let index = repositories.firstIndex(where: { $0.id == repositoryID }),
              !repositories[index].isAutoManaged,
              repositories[index].displayName != name
        else { return }
        repositories[index].displayName = name
        updateSummaryRepository(repositories[index])
        save()
    }

    func removeRepository(_ repository: RepositoryConfig) {
        let cascadeIDs: [UUID] = [repository.id]
            + repositories.filter { $0.parentRepositoryID == repository.id }.map(\.id)
        for id in cascadeIDs {
            tearDownRow(id: id)
        }
        if repository.parentRepositoryID == nil {
            lastWorktreeEntries.removeValue(forKey: repository.id)
        }
        save()
    }

    func updateEditor(for repository: RepositoryConfig, editor: EditorPreference) {
        guard let index = repositories.firstIndex(where: { $0.id == repository.id }) else { return }
        guard repositories[index].editor != editor else { return }
        repositories[index].editor = editor
        updateSummaryRepository(repositories[index])
        save()
    }

    func setHidden(_ repositoryID: UUID, isHidden: Bool) {
        guard let index = repositories.firstIndex(where: { $0.id == repositoryID }) else { return }
        guard repositories[index].isHidden != isHidden else { return }
        repositories[index].isHidden = isHidden
        updateSummaryRepository(repositories[index])
        save()
    }

    func setKeptSeparate(_ repositoryID: UUID, _ isKeptSeparate: Bool) {
        guard let index = repositories.firstIndex(where: { $0.id == repositoryID }) else { return }
        guard repositories[index].isKeptSeparate != isKeptSeparate else { return }
        repositories[index].isKeptSeparate = isKeptSeparate
        updateSummaryRepository(repositories[index])
        save()
    }

    func updateRecentCommitLimit(for repositoryID: UUID, limit: Int) {
        guard let index = repositories.firstIndex(where: { $0.id == repositoryID }) else { return }
        let clamped = RepositoryConfig.clampedRecentCommitLimit(limit)
        guard repositories[index].recentCommitLimit != clamped else { return }

        repositories[index].recentCommitLimit = clamped
        updateSummaryRepository(repositories[index])
        save()

        if commitHistories[repositoryID] != nil {
            loadRecentCommits(repositoryID: repositoryID, force: true)
        }
    }

    func loadRecentCommits(repositoryID: UUID, force: Bool = false) {
        guard let repository = repositories.first(where: { $0.id == repositoryID }) else { return }
        let limit = repository.recentCommitLimit
        let existing = commitHistories[repositoryID]

        if !force,
           let existing,
           existing.limit == limit,
           existing.isLoading || existing.errorMessage == nil {
            return
        }

        let requestID = UUID()
        commitHistories[repositoryID] = CommitHistoryState(
            requestID: requestID,
            limit: limit,
            commits: existing?.limit == limit ? existing?.commits ?? [] : [],
            isLoading: true,
            errorMessage: nil,
            fetchedAt: existing?.fetchedAt
        )

        let git = gitAccess(for: repository)
        Task.detached(priority: .utility) {
            do {
                let commits = try await git.run { try $0.recentCommits(repository, limit: limit) }
                await MainActor.run {
                    guard let current = self.repositories.first(where: { $0.id == repositoryID }),
                          current.recentCommitLimit == limit,
                          self.commitHistories[repositoryID]?.limit == limit,
                          self.commitHistories[repositoryID]?.requestID == requestID
                    else { return }

                    self.commitHistories[repositoryID] = CommitHistoryState(
                        requestID: requestID,
                        limit: limit,
                        commits: commits,
                        isLoading: false,
                        errorMessage: nil,
                        fetchedAt: Date()
                    )
                    let visibleSHAs = Set(commits.map(\.sha))
                    if let details = self.commitDetails[repositoryID], !visibleSHAs.contains(details.sha) {
                        self.commitDetails.removeValue(forKey: repositoryID)
                    }
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    guard self.repositories.contains(where: { $0.id == repositoryID }),
                          self.commitHistories[repositoryID]?.limit == limit,
                          self.commitHistories[repositoryID]?.requestID == requestID
                    else { return }
                    self.commitHistories[repositoryID]?.isLoading = false
                    self.commitHistories[repositoryID]?.errorMessage = message
                }
            }
        }
    }

    func loadCommitDetails(repositoryID: UUID, sha: String) {
        guard let repository = repositories.first(where: { $0.id == repositoryID }),
              let requestedLimit = commitHistories[repositoryID]?.limit,
              commitHistories[repositoryID]?.commits.contains(where: { $0.sha == sha }) == true
        else { return }

        if let existing = commitDetails[repositoryID],
           existing.sha == sha,
           existing.isLoading || existing.errorMessage == nil {
            return
        }

        let requestID = UUID()
        commitDetails[repositoryID] = CommitDetailsState(
            requestID: requestID, sha: sha, files: [], isLoading: true, errorMessage: nil
        )

        let git = gitAccess(for: repository)
        Task.detached(priority: .utility) {
            do {
                let files = try await git.run { try $0.commitDetails(repository, sha: sha) }
                await MainActor.run {
                    guard self.repositories.contains(where: { $0.id == repositoryID }),
                          self.commitHistories[repositoryID]?.limit == requestedLimit,
                          self.commitHistories[repositoryID]?.commits.contains(where: { $0.sha == sha }) == true,
                          self.commitDetails[repositoryID]?.requestID == requestID
                    else { return }
                    self.commitDetails[repositoryID] = CommitDetailsState(
                        requestID: requestID, sha: sha, files: files, isLoading: false, errorMessage: nil
                    )
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    guard self.repositories.contains(where: { $0.id == repositoryID }),
                          self.commitHistories[repositoryID]?.limit == requestedLimit,
                          self.commitHistories[repositoryID]?.commits.contains(where: { $0.sha == sha }) == true,
                          self.commitDetails[repositoryID]?.requestID == requestID
                    else { return }
                    self.commitDetails[repositoryID] = CommitDetailsState(
                        requestID: requestID, sha: sha, files: [], isLoading: false, errorMessage: message
                    )
                }
            }
        }
    }

    func refreshLoadedRecentCommits(groupID: UUID) {
        for repository in repositories where repository.groupID == groupID && commitHistories[repository.id] != nil {
            // Skip the refetch when the history is fresh and nothing material changed since it
            // was fetched. `refreshedAt` only advances on material summary changes (equality
            // ignores it), so a commit bumps it while an idle popover reopen does not. The 60s
            // cap bounds staleness for history rewrites that leave the working tree unchanged
            // (e.g. amending only a commit message).
            if let fetchedAt = commitHistories[repository.id]?.fetchedAt,
               Date().timeIntervalSince(fetchedAt) < 60,
               let changedAt = summaries[repository.id]?.refreshedAt,
               changedAt <= fetchedAt {
                continue
            }
            loadRecentCommits(repositoryID: repository.id, force: true)
        }
    }

    func moveRepository(_ repositoryID: UUID, toGroup groupID: UUID) {
        guard let index = repositories.firstIndex(where: { $0.id == repositoryID }) else { return }
        guard groups.contains(where: { $0.id == groupID }) else { return }
        guard repositories[index].groupID != groupID else { return }
        guard repositories[index].parentRepositoryID == nil else { return }

        repositories[index].groupID = groupID
        updateSummaryRepository(repositories[index])

        for childIndex in repositories.indices where repositories[childIndex].parentRepositoryID == repositoryID {
            repositories[childIndex].groupID = groupID
            updateSummaryRepository(repositories[childIndex])
        }

        save()
    }

    // MARK: - Groups

    @discardableResult
    func addGroup(name: String = "", diffColors: DiffColors = .default) -> RepositoryGroup {
        let group = RepositoryGroup(name: name, diffColors: diffColors)
        groups.append(group)
        save()
        return group
    }

    func renameGroup(_ groupID: UUID, to newName: String) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        guard groups[index].name != newName else { return }
        groups[index].name = newName
        save()
    }

    func updateGroupColors(_ groupID: UUID, diffColors: DiffColors) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        guard groups[index].diffColors != diffColors else { return }
        groups[index].diffColors = diffColors
        save()
    }

    func updateGroupBadgeLabel(_ groupID: UUID, badgeLabel: BadgeLabel?) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        guard groups[index].badgeLabel != badgeLabel else { return }
        groups[index].badgeLabel = badgeLabel
        save()
    }

    func setGroupHidden(_ groupID: UUID, isHidden: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        guard groups[index].isHidden != isHidden else { return }
        groups[index].isHidden = isHidden
        save()
    }

    func reorderGroups(_ orderedIDs: [UUID]) {
        let byID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reordered: [RepositoryGroup] = []
        reordered.reserveCapacity(groups.count)
        for id in orderedIDs {
            if let group = byID[id] {
                reordered.append(group)
            }
        }
        for group in groups where !orderedIDs.contains(group.id) {
            reordered.append(group)
        }
        guard reordered.count == groups.count, reordered != groups else { return }
        groups = reordered
        save()
    }

    func removeGroup(_ groupID: UUID, mode: GroupRemovalMode) {
        let parents = repositories.filter { $0.groupID == groupID && $0.parentRepositoryID == nil }

        switch mode {
        case .dissolveIntoStandalone:
            for parent in parents {
                let newGroup = RepositoryGroup(name: parent.displayName)
                groups.append(newGroup)
                if let index = repositories.firstIndex(where: { $0.id == parent.id }) {
                    repositories[index].groupID = newGroup.id
                    updateSummaryRepository(repositories[index])
                }
                for childIndex in repositories.indices where repositories[childIndex].parentRepositoryID == parent.id {
                    repositories[childIndex].groupID = newGroup.id
                    updateSummaryRepository(repositories[childIndex])
                }
            }
        case .deleteRepos:
            // Two-pass to avoid mutating `repositories` while iterating it.
            var idsToRemove: [UUID] = []
            for parent in parents {
                idsToRemove.append(parent.id)
                idsToRemove.append(contentsOf: repositories.filter { $0.parentRepositoryID == parent.id }.map(\.id))
            }
            for id in idsToRemove {
                tearDownRow(id: id)
            }
            for parent in parents {
                lastWorktreeEntries.removeValue(forKey: parent.id)
            }
        }
        groups.removeAll { $0.id == groupID }
        save()
    }

    // MARK: - Worktree-specific public surface

    /// True when the auto-managed row is the git-main worktree of its repo family
    /// (which `git worktree remove` cannot remove). Detected from the first entry in
    /// the parent's most-recent porcelain output.
    func isGitMainWorktree(repositoryID: UUID) -> Bool {
        guard let repo = repositories.first(where: { $0.id == repositoryID }),
              let parentID = repo.parentRepositoryID
        else { return false }
        // Fail closed until the parent's porcelain output is cached: the remove button stays
        // disabled rather than briefly enabling a destructive action on the main worktree.
        guard let entries = lastWorktreeEntries[parentID],
              let first = entries.first
        else { return true }
        return locationKey(first.path, on: repo.machineID) == repo.locationKey
    }

    /// Returns rows in a group with each parent immediately followed by its auto-managed children.
    /// When `includeHidden` is true, hidden parents (and their children) sink to the bottom.
    /// When false, hidden rows are filtered out.
    func orderedRepositories(in groupID: UUID, includeHidden: Bool) -> [RepositoryConfig] {
        let inGroup = repositories.filter { $0.groupID == groupID }
        // The user's order: rows not counted in totals stay where they were put, dimmed.
        let parents = inGroup.filter { $0.parentRepositoryID == nil }

        var result: [RepositoryConfig] = []
        result.reserveCapacity(inGroup.count)
        for parent in parents {
            // A hidden parent's children must not render as orphaned, indented rows.
            guard includeHidden || !parent.isHidden else { continue }
            result.append(parent)
            let children = repositories.filter { $0.parentRepositoryID == parent.id }
            result.append(contentsOf: includeHidden ? children : children.filter { !$0.isHidden })
        }
        return result
    }

    /// Apply a new display order to one set of siblings (see `RepositoryOrdering`).
    func reorderSiblings(_ orderedIDs: [UUID]) {
        guard let reordered = RepositoryOrdering.reorder(repositories, siblings: orderedIDs),
              reordered != repositories
        else { return }
        repositories = reordered
        save()
    }

    /// A group's checkouts gathered into projects, in the user's order. The popover shows only
    /// rows counted in totals, the main window shows all of them.
    func projects(in groupID: UUID, includeHidden: Bool) -> [Project] {
        Project.projects(in: orderedRepositories(in: groupID, includeHidden: includeHidden))
    }

    /// Put projects in this order; each brings all its checkouts along.
    func reorderProjects(_ projects: [Project]) {
        reorderSiblings(projects.flatMap(\.roots).map(\.id))
    }

    /// Move a project `offset` places among the ones one view lists.
    func moveProject(_ projectID: UUID, in groupID: UUID, by offset: Int, includeHidden: Bool) {
        var projects = projects(in: groupID, includeHidden: includeHidden)
        guard let from = projects.firstIndex(where: { $0.id == projectID }) else { return }
        let to = min(max(from + offset, 0), projects.count - 1)
        guard to != from else { return }
        projects.insert(projects.remove(at: from), at: to)
        reorderProjects(projects)
    }

    /// Sums added/removed lines across a group's non-hidden repositories.
    func aggregateVisibleTotals(groupID: UUID) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for repository in repositories where repository.groupID == groupID && !repository.isHidden {
            if let summary = summaries[repository.id] {
                added += summary.addedLines
                removed += summary.removedLines
            }
        }
        return (added, removed)
    }

    func clearWorktreeRemovalError() {
        lastWorktreeRemovalError = nil
        lastWorktreeRemovalRepositoryID = nil
    }

    func reportEditorError(_ message: String) {
        lastEditorError = message
    }

    func clearEditorError() {
        lastEditorError = nil
    }

    /// Confirmation text for worktree removal, shared by the settings sheet and the menu-bar popover.
    func worktreeRemovalMessage(for repositoryID: UUID) -> String {
        guard let child = repositories.first(where: { $0.id == repositoryID }) else { return "" }
        let parentName = repositories.first(where: { $0.id == child.parentRepositoryID })?.displayName ?? "its repository"
        let preservationMessage: String
        switch summaries[repositoryID]?.branch {
        case .some(.branch(let name)):
            preservationMessage = "The branch `\(name)` is preserved and can be checked out elsewhere."
        case .some(.detached(let sha)):
            preservationMessage = "Detached commit `\(sha)` may eventually be pruned if nothing else references it. Create a branch first if it must be kept."
        default:
            preservationMessage = "Create a branch first if the checked-out commit must be kept."
        }
        return "This deletes the directory at \(child.path) and removes it from \(parentName). Ignored files in it, such as .env files or build output, are deleted too. \(preservationMessage)"
    }

    func removeWorktree(repositoryID: UUID) {
        guard let child = repositories.first(where: { $0.id == repositoryID }) else { return }
        guard child.machineID == nil else {
            lastWorktreeRemovalError = "Diffy only reads on other machines."
            return
        }
        guard let parentID = child.parentRepositoryID,
              let parent = repositories.first(where: { $0.id == parentID }) else { return }

        let childPath = child.path
        let parentPath = parent.path
        let mutator = self.worktreeMutator

        Task.detached(priority: .userInitiated) {
            do {
                try mutator.remove(parentPath: parentPath, worktreePath: childPath)
                await MainActor.run {
                    self.lastWorktreeRemovalError = nil
                    self.lastWorktreeRemovalRepositoryID = nil
                    // FSEvents on the parent's .git/worktrees/ will drive natural reconcile; trigger
                    // an immediate refresh too so the row drops without waiting on the debounce.
                    self.refresh(repositoryID: parentID)
                }
            } catch {
                await MainActor.run {
                    self.lastWorktreeRemovalError = error.localizedDescription
                    self.lastWorktreeRemovalRepositoryID = repositoryID
                }
            }
        }
    }

    // MARK: - Batch replace

    /// Swap in a whole new setup at once (what `diffy apply` produces): one assignment each of
    /// the summaries, rows and groups, so the menu bar rebuilds once, and one save. New rows
    /// get a watcher and a first refresh; removed rows are torn down. Everything is refreshed
    /// afterwards, so moved and promoted rows and their old parents settle.
    func replaceConfiguration(
        groups newGroups: [RepositoryGroup],
        repositories newRepositories: [RepositoryConfig],
        machines newMachines: [Machine] = []
    ) {
        let oldIDs = Set(repositories.map(\.id))
        let newIDs = Set(newRepositories.map(\.id))
        let removedIDs = oldIDs.subtracting(newIDs)

        var newSummaries = summaries
        for id in removedIDs {
            newSummaries.removeValue(forKey: id)
            commitHistories.removeValue(forKey: id)
            commitDetails.removeValue(forKey: id)
            refreshRequestIDs.removeValue(forKey: id)
            lastWorktreeEntries.removeValue(forKey: id)
            watchers[id]?.stop()
            watchers.removeValue(forKey: id)
        }
        for repository in newRepositories {
            if var summary = newSummaries[repository.id] {
                summary.repository = repository
                newSummaries[repository.id] = summary
            } else if repository.machineID == nil {
                newSummaries[repository.id] = .empty(for: repository)
            }
        }
        let oldPaths = Dictionary(repositories.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })

        summaries = newSummaries
        repositories = newRepositories
        groups = newGroups
        for gone in machines where !newMachines.contains(where: { $0.id == gone.id }) {
            links.removeValue(forKey: gone.id)?.disconnect()
            machineStates.removeValue(forKey: gone.id)
        }
        machines = newMachines
        for machine in newMachines {
            if let link = links[machine.id] {
                link.update(machine)
                machines = machines.map { $0.id == machine.id ? link.machine : $0 }
            } else {
                let link = makeLink(machine)
                adopt(link)
                link.connect()
            }
        }
        save()

        for repository in newRepositories where oldPaths[repository.id] != repository.path {
            restartWatcher(for: repository)
        }
        refreshAll()
    }

    // MARK: - Waiting for refreshes

    /// True while a refresh of the row is in flight (including its very first one).
    func isRefreshing(_ repositoryID: UUID) -> Bool {
        if refreshRequestIDs[repositoryID] != nil { return true }
        // A machine still connecting will be read as soon as it answers.
        guard summaries[repositoryID] == nil,
              let machineID = repositories.first(where: { $0.id == repositoryID })?.machineID
        else { return false }
        return machineStates[machineID]?.status == .connecting
    }

    /// Wait until none of the rows `scope` returns is refreshing, or until `timeout`. `scope` is
    /// re-read each time, so worktrees a parent's refresh discovers are waited for too.
    func waitForRefreshes(of scope: () -> [UUID], timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, scope().contains(where: isRefreshing) {
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    // MARK: - Refresh plumbing

    func refreshAll() {
        repositories.forEach(refresh)
    }

    func refresh(repositoryID: UUID) {
        guard let repository = repositories.first(where: { $0.id == repositoryID }) else { return }
        refresh(repository)
    }

    /// Git for a row, wherever it is. Fails with `MachineUnavailable` while its machine is away.
    func gitAccess(for repository: RepositoryConfig) -> GitAccess {
        guard let id = repository.machineID else { return GitAccess(client: .success(gitClient), queue: nil) }
        let client = Result<GitClient, Error> {
            guard let link = links[id] else { throw MachineUnavailable("Its machine isn't in Diffy any more.") }
            return try link.gitClient()
        }
        return GitAccess(client: client, queue: links[id]?.queue)
    }

    private func refresh(_ repository: RepositoryConfig) {
        let requestID = UUID()
        refreshRequestIDs[repository.id] = requestID

        let isParentRefresh = (repository.parentRepositoryID == nil)
        let parentPath: String
        let parentID: UUID

        if let pid = repository.parentRepositoryID,
           let parent = repositories.first(where: { $0.id == pid }) {
            parentPath = parent.path
            parentID = parent.id
        } else {
            parentPath = repository.path
            parentID = repository.id
        }

        // Children that have a cached parent porcelain output skip their own porcelain call
        // (saves N+1 git subprocesses per parent refresh wave). Branch info may be up to one
        // refresh cycle stale, which is acceptable.
        let cachedBranch: BranchInfo?
        if !isParentRefresh {
            cachedBranch = worktreeEntry(for: repository, in: lastWorktreeEntries[parentID])?.branch
        } else {
            cachedBranch = nil
        }
        let useCachedBranchOnly = !isParentRefresh && cachedBranch != nil

        let git = gitAccess(for: repository)
        let readsOrigin = isParentRefresh && (repository.origin == nil || !originsRead.contains(repository.id))
        Task.detached(priority: .utility) {
            do {
                let branch: BranchInfo?
                var entries: [WorktreeEntry]? = nil

                if useCachedBranchOnly {
                    branch = cachedBranch
                } else {
                    let fetched = try await git.run { try $0.discoverWorktrees(parentPath: parentPath) }
                    entries = fetched
                    branch = self.worktreeEntry(for: repository, in: fetched)?.branch
                }
                let summary = try await git.run { try $0.summarize(repository, branch: branch) }
                // Outer nil: not asked, or the read failed, so the last known origin stays.
                let origin: String?? = readsOrigin
                    ? try? await git.run { String??.some(try $0.origin(path: repository.path)) }
                    : nil

                await MainActor.run {
                    guard self.refreshRequestIDs[repository.id] == requestID,
                          self.repositories.contains(where: { $0.id == repository.id })
                    else { return }
                    self.refreshRequestIDs.removeValue(forKey: repository.id)
                    if self.summaries[repository.id] != summary {
                        self.summaries[repository.id] = summary
                    }
                    if let origin { self.setOrigin(origin, for: repository.id) }
                    if isParentRefresh, let entries {
                        if self.lastWorktreeEntries[parentID] != entries {
                            self.lastWorktreeEntries[parentID] = entries
                        }
                        self.reconcileChildren(parentID: parentID, entries: entries)
                    }
                }
            } catch {
                let result = RepoDiffSummary.empty(for: repository).withError(error.localizedDescription)
                await MainActor.run {
                    guard self.refreshRequestIDs[repository.id] == requestID,
                          self.repositories.contains(where: { $0.id == repository.id })
                    else { return }
                    self.refreshRequestIDs.removeValue(forKey: repository.id)
                    // The machine is away, which says nothing about the repository.
                    if error is MachineUnavailable { return }
                    if self.summaries[repository.id] != result {
                        self.summaries[repository.id] = result
                    }
                }
            }
        }
    }

    private func setOrigin(_ origin: String?, for repositoryID: UUID) {
        originsRead.insert(repositoryID)
        guard let index = repositories.firstIndex(where: { $0.id == repositoryID }),
              repositories[index].origin != origin
        else { return }
        repositories[index].origin = origin
        updateSummaryRepository(repositories[index])
        save()
    }

    /// Add/remove auto-managed child rows so they mirror the family-owner policy.
    private func reconcileChildren(parentID: UUID, entries: [WorktreeEntry]) {
        guard let parent = repositories.first(where: { $0.id == parentID }) else { return }

        let expected = WorktreeInventoryPolicy.desiredAutoManagedChildren(
            parent: parent,
            repositories: repositories,
            entries: entries
        )
        let expectedLocations = Set(expected.map(\.location))

        let currentChildren = repositories.filter { $0.parentRepositoryID == parentID }
        let duplicateChildIDs = Set(WorktreeInventoryPolicy.duplicateRepositoryIDsToRemove(repositories: currentChildren))
        var currentByLocation: [String: RepositoryConfig] = [:]
        for child in currentChildren where !duplicateChildIDs.contains(child.id) {
            currentByLocation[child.locationKey] = child
        }
        let currentLocations = Set(currentByLocation.keys)

        var mutated = false

        let stale = WorktreeInventoryPolicy.staleDismissals(of: parent, entries: entries)
        if !stale.isEmpty, let parentIndex = repositories.firstIndex(where: { $0.id == parentID }) {
            repositories[parentIndex].dismissedWorktrees.removeAll { stale.contains($0) }
            mutated = true
        }

        for id in duplicateChildIDs {
            tearDownRow(id: id)
            mutated = true
        }

        let gone = currentLocations.subtracting(expectedLocations)
        if !gone.isEmpty {
            for location in gone {
                guard let child = currentByLocation[location] else { continue }
                tearDownRow(id: child.id)
            }
            mutated = true
        }

        for candidate in expected {
            let location = candidate.location
            let entry = candidate.entry

            if let child = currentByLocation[location],
               let index = repositories.firstIndex(where: { $0.id == child.id }) {
                let displayName = worktreeDisplayName(for: entry)
                let shouldRestartWatcher = repositories[index].path != entry.path
                if repositories[index].displayName != displayName
                    || repositories[index].path != entry.path
                    || repositories[index].groupID != parent.groupID
                    || repositories[index].parentRepositoryID != parent.id
                    || repositories[index].isAutoManaged != true {
                    repositories[index].displayName = displayName
                    repositories[index].path = entry.path
                    repositories[index].groupID = parent.groupID
                    repositories[index].parentRepositoryID = parent.id
                    repositories[index].isAutoManaged = true
                    updateSummaryRepository(repositories[index])
                    if shouldRestartWatcher {
                        restartWatcher(for: repositories[index])
                    }
                    mutated = true
                }
                continue
            }

            if let index = repositories.firstIndex(where: { repo in
                repo.isAutoManaged && repo.locationKey == location
            }) {
                repositories[index].displayName = worktreeDisplayName(for: entry)
                repositories[index].path = entry.path
                repositories[index].groupID = parent.groupID
                repositories[index].parentRepositoryID = parent.id
                repositories[index].isAutoManaged = true
                updateSummaryRepository(repositories[index])
                restartWatcher(for: repositories[index])
                mutated = true
                continue
            }

            let child = RepositoryConfig(
                displayName: worktreeDisplayName(for: entry),
                path: entry.path,
                machineID: parent.machineID,
                groupID: parent.groupID,
                parentRepositoryID: parent.id,
                isAutoManaged: true
            )
            repositories.append(child)
            seedRow(child)
            mutated = true
        }

        if mutated {
            save()
        }
    }

    private func worktreeDisplayName(for entry: WorktreeEntry) -> String {
        switch entry.branch {
        case .branch(let name): name
        default: URL(fileURLWithPath: entry.path).lastPathComponent
        }
    }

    // MARK: - Row lifecycle helpers

    /// Install a freshly-created `RepositoryConfig` that's already in `repositories`:
    /// seed an empty summary, start a watcher, and trigger a first refresh.
    private func seedRow(_ config: RepositoryConfig) {
        // On another machine a first read can fail for lack of a connection, so an unread row
        // has no summary rather than one that looks clean.
        if config.machineID == nil { summaries[config.id] = .empty(for: config) }
        startWatcher(for: config)
        refresh(config)
    }

    /// Remove every trace of a row from `repositories`, `summaries`, and `watchers`.
    /// Idempotent — missing entries are no-ops.
    private func tearDownRow(id: UUID) {
        repositories.removeAll { $0.id == id }
        summaries.removeValue(forKey: id)
        commitHistories.removeValue(forKey: id)
        commitDetails.removeValue(forKey: id)
        refreshRequestIDs.removeValue(forKey: id)
        watchers[id]?.stop()
        watchers.removeValue(forKey: id)
    }

    private func rebuildWatchers() {
        watchers.values.forEach { $0.stop() }
        watchers.removeAll()
        repositories.forEach(startWatcher)
    }

    private func startWatcher(for repository: RepositoryConfig) {
        guard repository.machineID == nil else { return } // see `syncWatches`
        let gitdir = resolveLinkedWorktreeGitdir(at: repository.path)

        let watcher = RepositoryWatcher(repositoryPath: repository.path, gitdirPath: gitdir) { [weak self] in
            Task { @MainActor in
                self?.refresh(repositoryID: repository.id)
            }
        }

        if watcher.start() {
            watchers[repository.id] = watcher
        }
    }

    private func restartWatcher(for repository: RepositoryConfig) {
        watchers[repository.id]?.stop()
        watchers.removeValue(forKey: repository.id)
        startWatcher(for: repository)
    }

    private static func defaultStorageURL() -> URL {
        ControlProtocol.stateFileURL()
    }

    var storageFileURL: URL { storageURL }

    private func updateSummaryRepository(_ repository: RepositoryConfig) {
        if var summary = summaries[repository.id] {
            summary.repository = repository
            summaries[repository.id] = summary
        }
    }
}

private extension RepoDiffSummary {
    func withError(_ message: String) -> RepoDiffSummary {
        var copy = self
        copy.errorMessage = message
        return copy
    }
}
