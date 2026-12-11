import Foundation

/// A whole Diffy setup as a file: what `diffy export` writes and `diffy apply` reads.
///
/// Groups match by name and repositories by path. A field left out means "leave it as it is"
/// for something that exists and "the default" for something new, so a short file that lists
/// only what it cares about is fine. Linked worktrees Diffy finds by itself are not listed;
/// they follow their repository.
public struct SetupDocument: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var groups: [SetupGroup]

    public init(version: Int = SetupDocument.currentVersion, groups: [SetupGroup]) {
        self.version = version
        self.groups = groups
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case groups
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        groups = try container.decodeIfPresent([SetupGroup].self, forKey: .groups) ?? []
    }
}

public struct SetupGroup: Codable, Hashable, Sendable {
    public var name: String
    /// Badge pill: a hex, a color name, or `none`.
    public var color: String?
    /// A hex, a color name, or `system`.
    public var additionColor: String?
    /// A hex, a color name, or `system`.
    public var removalColor: String?
    /// One or two characters or one emoji; `none` clears it.
    public var label: String?
    /// leading or trailing (above and below show in the Classic interface only).
    public var labelPosition: String?
    /// True removes the group's badge from the menu bar.
    public var hidden: Bool?
    /// The group's repositories, in order. Left out, the group's rows are left as they are,
    /// even with `--prune`.
    public var repositories: [SetupRepository]?

    public init(
        name: String,
        color: String? = nil,
        additionColor: String? = nil,
        removalColor: String? = nil,
        label: String? = nil,
        labelPosition: String? = nil,
        hidden: Bool? = nil,
        repositories: [SetupRepository]? = nil
    ) {
        self.name = name
        self.color = color
        self.additionColor = additionColor
        self.removalColor = removalColor
        self.label = label
        self.labelPosition = labelPosition
        self.hidden = hidden
        self.repositories = repositories
    }

    private enum CodingKeys: String, CodingKey {
        case name, color, additionColor, removalColor, label, labelPosition, hidden, repositories
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        color = try container.decodeIfPresent(String.self, forKey: .color)
        additionColor = try container.decodeIfPresent(String.self, forKey: .additionColor)
        removalColor = try container.decodeIfPresent(String.self, forKey: .removalColor)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        labelPosition = try container.decodeIfPresent(String.self, forKey: .labelPosition)
        hidden = try container.decodeIfPresent(Bool.self, forKey: .hidden)
        repositories = try container.decodeIfPresent([SetupRepository].self, forKey: .repositories)
    }
}

public struct SetupRepository: Codable, Hashable, Sendable {
    /// Absolute path (`~` is expanded).
    public var path: String
    /// Defaults to the folder name.
    public var name: String?
    public var countInTotals: Bool?
    /// `default`, `app:<bundle id>` or `command:<shell command>`.
    public var editor: String?
    public var recentCommitLimit: Int?
    /// Worktrees under this repository to keep out of Diffy.
    public var hiddenWorktrees: [HiddenWorktreeInfo]?

    public init(
        path: String,
        name: String? = nil,
        countInTotals: Bool? = nil,
        editor: String? = nil,
        recentCommitLimit: Int? = nil,
        hiddenWorktrees: [HiddenWorktreeInfo]? = nil
    ) {
        self.path = path
        self.name = name
        self.countInTotals = countInTotals
        self.editor = editor
        self.recentCommitLimit = recentCommitLimit
        self.hiddenWorktrees = hiddenWorktrees
    }
}

extension SetupDocument {
    /// The current setup, every field written out, in menu-bar and display order.
    public init(groups: [RepositoryGroup], repositories: [RepositoryConfig]) {
        self.init(groups: groups.map { group in
            SetupGroup(
                name: group.name,
                color: group.diffColors.badgeBackgroundHex ?? "none",
                additionColor: group.diffColors.additionHex == DiffColors.default.additionHex ? "system" : group.diffColors.additionHex,
                removalColor: group.diffColors.removalHex == DiffColors.default.removalHex ? "system" : group.diffColors.removalHex,
                label: group.badgeLabel?.text ?? "none",
                labelPosition: group.badgeLabel?.position.rawValue,
                hidden: group.isHidden,
                repositories: repositories
                    .filter { $0.groupID == group.id && !$0.isAutoManaged && $0.parentRepositoryID == nil }
                    .map { repository in
                        SetupRepository(
                            path: repository.path,
                            name: repository.displayName,
                            countInTotals: !repository.isHidden,
                            editor: EditorSpec.string(for: repository.editor),
                            recentCommitLimit: repository.recentCommitLimit,
                            hiddenWorktrees: repository.dismissedWorktrees.isEmpty ? nil : repository.dismissedWorktrees.map(HiddenWorktreeInfo.init)
                        )
                    }
            )
        })
    }
}
