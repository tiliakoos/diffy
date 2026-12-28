import Foundation

public struct WorktreeChildCandidate: Equatable, Sendable {
    /// See `locationKey(_:on:)`.
    public var location: String
    public var entry: WorktreeEntry

    public init(location: String, entry: WorktreeEntry) {
        self.location = location
        self.entry = entry
    }
}

public enum WorktreeInventoryPolicy {
    /// The user-added row that lists a repository's unadded worktrees under itself: of the
    /// family's user-added rows, the one git lists first. That is the main worktree when the
    /// user added it. Git's order, not the display order, so reordering rows never moves
    /// worktrees to a different parent.
    public static func familyOwnerID(repositories: [RepositoryConfig], entries: [WorktreeEntry], machineID: UUID? = nil) -> UUID? {
        let members = familyMembers(repositories: repositories, entries: entries, machineID: machineID)
        for entry in entries {
            let location = locationKey(entry.path, on: machineID)
            if let owner = members.first(where: { $0.locationKey == location }) {
                return owner.id
            }
        }
        return nil
    }

    public static func desiredAutoManagedChildren(
        parent: RepositoryConfig,
        repositories: [RepositoryConfig],
        entries: [WorktreeEntry]
    ) -> [WorktreeChildCandidate] {
        let machineID = parent.machineID
        guard familyOwnerID(repositories: repositories, entries: entries, machineID: machineID) == parent.id else { return [] }

        let userManaged = Set(repositories.filter { !$0.isAutoManaged }.map(\.locationKey))
        let dismissed = familyMembers(repositories: repositories, entries: entries, machineID: machineID).flatMap(\.dismissedWorktrees)

        var seen = Set<String>()
        var result: [WorktreeChildCandidate] = []
        result.reserveCapacity(entries.count)

        for entry in entries {
            if entry.isPrunable { continue }
            if case .bare = entry.branch { continue }

            let location = locationKey(entry.path, on: machineID)
            if userManaged.contains(location) { continue }
            if dismissed.contains(where: { $0.matches(entry) }) { continue }
            guard seen.insert(location).inserted else { continue }

            result.append(WorktreeChildCandidate(location: location, entry: entry))
        }

        return result
    }

    /// Dismissals that no longer hide anything: the worktree is gone, or its path now has a
    /// different branch checked out (which shows it again).
    public static func staleDismissals(of repository: RepositoryConfig, entries: [WorktreeEntry]) -> [DismissedWorktree] {
        repository.dismissedWorktrees.filter { dismissed in
            !entries.contains(where: { dismissed.matches($0) })
        }
    }

    /// User-added rows whose paths are worktrees of this family.
    private static func familyMembers(repositories: [RepositoryConfig], entries: [WorktreeEntry], machineID: UUID?) -> [RepositoryConfig] {
        let locations = Set(entries.map { locationKey($0.path, on: machineID) })
        return repositories.filter { !$0.isAutoManaged && locations.contains($0.locationKey) }
    }

    public static func duplicateRepositoryIDsToRemove(repositories: [RepositoryConfig]) -> [UUID] {
        var buckets: [String: [RepositoryConfig]] = [:]
        for repo in repositories {
            buckets[repo.locationKey, default: []].append(repo)
        }

        var remove = Set<UUID>()
        for bucket in buckets.values where bucket.count > 1 {
            let keep = bucket.first { !$0.isAutoManaged } ?? bucket[0]
            for repo in bucket where repo.id != keep.id {
                remove.insert(repo.id)
            }
        }

        return repositories.map(\.id).filter { remove.contains($0) }
    }
}
