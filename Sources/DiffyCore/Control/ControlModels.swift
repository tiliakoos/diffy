import Foundation

// The shapes the CLI prints with `--json`. They are written for people and agents reading
// them, not for persistence: plain strings instead of the stored enum encodings, names next to
// ids, and words instead of git's status letters.

public enum RepositoryKind: String, Codable, Hashable, Sendable {
    /// A row the user added (or tracked separately).
    case repository
    /// A linked worktree Diffy found under a repository and shows beneath it.
    case worktree
}

public struct GroupInfo: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// 1-based place in the menu bar, counting hidden groups.
    public var position: Int
    public var visibleInMenuBar: Bool
    /// The badge pill color, or nil for none (the sidebar then uses a palette color).
    public var color: String?
    /// `system` (adaptive green) or a hex.
    public var additionColor: String
    /// `system` (adaptive red) or a hex.
    public var removalColor: String
    public var label: String?
    public var labelPosition: String?
    /// Rows the user added.
    public var repositoryCount: Int
    /// Linked worktrees found under those rows.
    public var worktreeCount: Int

    public init(group: RepositoryGroup, position: Int, repositories: [RepositoryConfig]) {
        let members = repositories.filter { $0.groupID == group.id }
        id = group.id
        name = group.name
        self.position = position
        visibleInMenuBar = !group.isHidden
        color = group.diffColors.badgeBackgroundHex
        additionColor = group.diffColors.additionHex == DiffColors.default.additionHex ? "system" : group.diffColors.additionHex
        removalColor = group.diffColors.removalHex == DiffColors.default.removalHex ? "system" : group.diffColors.removalHex
        label = group.badgeLabel?.text
        labelPosition = group.badgeLabel?.position.rawValue
        repositoryCount = members.filter { !$0.isAutoManaged }.count
        worktreeCount = members.filter(\.isAutoManaged).count
    }
}

public struct HiddenWorktreeInfo: Codable, Hashable, Sendable {
    public var path: String
    public var branch: String?

    public init(path: String, branch: String?) {
        self.path = path
        self.branch = branch
    }

    public init(_ dismissal: DismissedWorktree) {
        self.init(path: dismissal.path, branch: dismissal.branch)
    }
}

public struct RepositoryInfo: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var path: String
    /// The machine it is on; absent for this Mac.
    public var machine: String?
    public var kind: RepositoryKind
    public var groupID: UUID
    public var groupName: String
    public var parentID: UUID?
    public var parentName: String?
    /// Checkouts of one project in a group share these, whichever machine they're on.
    public var project: String?
    public var projectID: UUID?
    /// True when the user keeps it apart from the project's other checkouts.
    public var separate: Bool?
    public var countInTotals: Bool
    /// `default`, `app:<bundle id>` or `command:<shell command>`.
    public var editor: String
    public var recentCommitLimit: Int
    /// Worktrees under this row the user chose to stop tracking.
    public var hiddenWorktrees: [HiddenWorktreeInfo]

    public init(repository: RepositoryConfig, groups: [RepositoryGroup], repositories: [RepositoryConfig], machines: [Machine] = [], project: Project? = nil) {
        id = repository.id
        name = repository.displayName
        path = repository.path
        machine = machines.first { $0.id == repository.machineID }?.name
        kind = repository.isAutoManaged ? .worktree : .repository
        groupID = repository.groupID
        groupName = groups.first { $0.id == repository.groupID }?.name ?? ""
        parentID = repository.parentRepositoryID
        parentName = repository.parentRepositoryID.flatMap { id in repositories.first { $0.id == id }?.displayName }
        self.project = project?.name
        projectID = project?.id
        separate = repository.isKeptSeparate ? true : nil
        countInTotals = !repository.isHidden
        editor = EditorSpec.string(for: repository.editor)
        recentCommitLimit = repository.recentCommitLimit
        hiddenWorktrees = repository.dismissedWorktrees.map(HiddenWorktreeInfo.init)
    }
}

public struct FileChange: Codable, Hashable, Sendable {
    public var path: String
    /// modified, added, deleted, renamed, copied, untracked or conflict.
    public var status: String
    public var staged: Bool
    public var added: Int
    public var removed: Int
    public var binary: Bool
    /// Untracked and over Diffy's 1 MB line-count cap, so its lines aren't counted.
    public var tooLarge: Bool

    public init(_ file: ChangedFileSummary) {
        path = file.path
        status = FileChange.word(forStatusLetter: file.displayStatus)
        staged = file.section == .staged
        added = file.addedLines
        removed = file.removedLines
        binary = file.isBinary
        tooLarge = file.isTooLarge
    }

    public static func word(forStatusLetter letter: String) -> String {
        switch letter {
        case GitChangeStatus.added.displayStatus: "added"
        case GitChangeStatus.deleted.displayStatus: "deleted"
        case GitChangeStatus.renamed.displayStatus: "renamed"
        case GitChangeStatus.copied.displayStatus: "copied"
        case GitChangeStatus.untracked.displayStatus: "untracked"
        case GitChangeStatus.conflicted.displayStatus: "conflict"
        default: "modified"
        }
    }

    /// Staged then unstaged changes, with a conflicted file listed once (git reports it in both).
    public static func list(from summary: RepoDiffSummary) -> [FileChange] {
        var result = summary.stagedFiles.map(FileChange.init)
        let conflicted = Set(result.filter { $0.status == "conflict" }.map(\.path))
        result += summary.unstagedFiles.map(FileChange.init).filter { !($0.status == "conflict" && conflicted.contains($0.path)) }
        return result
    }
}

public struct RepositoryStatus: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var path: String
    /// The machine it is on; absent for this Mac.
    public var machine: String?
    /// True when that machine can't be reached: the counts are the last known ones.
    public var offline: Bool?
    /// When it last answered, while offline.
    public var lastSeen: Date?
    public var kind: RepositoryKind
    public var parentName: String?
    /// Checkouts of one project in a group share these, whichever machine they're on.
    public var project: String?
    public var projectID: UUID?
    public var countInTotals: Bool
    public var branch: String?
    /// Short SHA when HEAD is detached.
    public var detachedAt: String?
    public var added: Int
    public var removed: Int
    public var changedFiles: Int
    /// Changed files git counts no lines for (images, archives…).
    public var binaryFiles: Int
    public var clean: Bool
    /// True when Diffy hasn't finished reading this repository yet; the counts are not real.
    public var pending: Bool
    public var error: String?
    /// When the counts last changed (or when Diffy started, if they haven't since).
    public var changedAt: Date?
    /// Present with `--files`.
    public var files: [FileChange]?

    public init(repository: RepositoryConfig, summary: RepoDiffSummary?, parentName: String?, pending: Bool, includeFiles: Bool, machine: MachineInfo? = nil, project: Project? = nil) {
        id = repository.id
        name = repository.displayName
        path = repository.path
        self.machine = machine?.name
        offline = machine.map { $0.status == .offline }
        lastSeen = machine?.lastSeen
        kind = repository.isAutoManaged ? .worktree : .repository
        self.parentName = parentName
        self.project = project?.name
        projectID = project?.id
        countInTotals = !repository.isHidden
        switch summary?.branch {
        case .branch(let name): branch = name
        case .detached(let sha): detachedAt = sha
        default: break
        }
        let files = summary.map(FileChange.list) ?? []
        added = summary?.addedLines ?? 0
        removed = summary?.removedLines ?? 0
        changedFiles = files.count
        binaryFiles = files.filter(\.binary).count
        error = summary?.errorMessage
        self.pending = pending || summary == nil
        clean = !self.pending && error == nil && files.isEmpty
        changedAt = summary?.refreshedAt
        self.files = includeFiles ? files : nil
    }
}

public struct GroupStatus: Codable, Hashable, Sendable {
    public var group: GroupInfo
    /// Totals of the rows counted in totals, as the menu-bar badge shows them.
    public var added: Int
    public var removed: Int
    public var repositories: [RepositoryStatus]

    public init(group: GroupInfo, added: Int, removed: Int, repositories: [RepositoryStatus]) {
        self.group = group
        self.added = added
        self.removed = removed
        self.repositories = repositories
    }
}

public struct StatusReport: Codable, Hashable, Sendable {
    public var groups: [GroupStatus]

    public init(groups: [GroupStatus]) {
        self.groups = groups
    }
}

public struct CommitFile: Codable, Hashable, Sendable {
    public var path: String
    public var previousPath: String?
    public var status: String
    public var added: Int
    public var removed: Int
    public var binary: Bool

    public init(_ file: HistoricalChangedFile) {
        path = file.path
        previousPath = file.previousPath
        status = FileChange.word(forStatusLetter: file.displayStatus)
        added = file.addedLines
        removed = file.removedLines
        binary = file.isBinary
    }
}

public struct CommitInfo: Codable, Hashable, Sendable {
    public var sha: String
    public var shortSHA: String
    public var subject: String
    public var date: Date
    /// True when the upstream has it, false when it's only local, nil with no upstream.
    public var pushed: Bool?

    public init(_ commit: RecentCommitSummary) {
        sha = commit.sha
        shortSHA = commit.shortSHA
        subject = commit.subject
        date = commit.committedAt
        switch commit.publicationStatus {
        case .onUpstream: pushed = true
        case .localOnly: pushed = false
        case .noUpstream: pushed = nil
        }
    }
}

public struct HistoryReport: Codable, Hashable, Sendable {
    public var repositoryName: String
    public var path: String
    /// The upstream ref commits are compared against, nil when the branch has none.
    public var upstream: String?
    /// How many commits were asked for (git log is capped at 20).
    public var limit: Int
    public var commits: [CommitInfo]
    /// Unpushed commits among `commits` only; there may be more past the limit.
    public var unpushedInList: Int
    /// The commit `--sha` asked about, with its files.
    public var sha: String?
    public var files: [CommitFile]?

    public init(
        repositoryName: String,
        path: String,
        limit: Int,
        commits: [RecentCommitSummary],
        sha: String? = nil,
        files: [HistoricalChangedFile]? = nil
    ) {
        self.repositoryName = repositoryName
        self.path = path
        self.limit = limit
        self.commits = commits.map(CommitInfo.init)
        upstream = commits.lazy.compactMap { commit -> String? in
            switch commit.publicationStatus {
            case .onUpstream(let ref), .localOnly(let ref): ref
            case .noUpstream: nil
            }
        }.first
        unpushedInList = self.commits.filter { $0.pushed == false }.count
        self.sha = sha
        self.files = files?.map(CommitFile.init)
    }
}

public struct ChangeReport: Codable, Hashable, Sendable {
    public var message: String
    public var groups: [GroupInfo]
    public var repositories: [RepositoryInfo]

    public init(message: String, groups: [GroupInfo] = [], repositories: [RepositoryInfo] = []) {
        self.message = message
        self.groups = groups
        self.repositories = repositories
    }
}

public struct SettingsInfo: Codable, Hashable, Sendable {
    /// modern or classic.
    public var interface: String
    /// standard or glass (Classic interface only).
    public var appearance: String
    public var launchAtLogin: Bool
    public var launchAtLoginError: String?
    public var appVersion: String
    public var stateFile: String

    public init(
        interface: String,
        appearance: String,
        launchAtLogin: Bool,
        launchAtLoginError: String?,
        appVersion: String,
        stateFile: String
    ) {
        self.interface = interface
        self.appearance = appearance
        self.launchAtLogin = launchAtLogin
        self.launchAtLoginError = launchAtLoginError
        self.appVersion = appVersion
        self.stateFile = stateFile
    }
}

public struct MachineInfo: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
        case connecting, connected, offline
    }

    public var id: UUID
    public var name: String
    public var address: String
    public var status: Status
    /// Changes show up at once; otherwise Diffy checks every 10 seconds.
    public var live: Bool
    /// Why it is offline.
    public var error: String?
    /// When it last answered, while offline (unknown if it hasn't since Diffy started).
    public var lastSeen: Date?
    public var repositoryCount: Int

    public init(machine: Machine, status: Status, live: Bool, error: String?, lastSeen: Date?, repositoryCount: Int) {
        id = machine.id
        name = machine.name
        address = machine.address
        self.status = status
        self.live = live
        self.error = error
        self.lastSeen = lastSeen
        self.repositoryCount = repositoryCount
    }
}

/// A machine and the repositories found on it, as `diffy repo add` takes them.
public struct MachineReport: Codable, Hashable, Sendable {
    public struct Found: Codable, Hashable, Sendable {
        public var reference: String
        public var tracked: Bool

        public init(reference: String, tracked: Bool) {
            self.reference = reference
            self.tracked = tracked
        }
    }

    public var message: String
    public var machine: MachineInfo
    public var found: [Found]

    public init(message: String, machine: MachineInfo, found: [Found]) {
        self.message = message
        self.machine = machine
        self.found = found
    }
}

public struct ApplyReport: Codable, Hashable, Sendable {
    public var dryRun: Bool
    /// One line per change, in the order they apply. Empty when the setup already matches.
    public var changes: [String]

    public init(dryRun: Bool, changes: [String]) {
        self.dryRun = dryRun
        self.changes = changes
    }
}
