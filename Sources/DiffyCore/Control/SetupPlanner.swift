import Foundation

/// What `diffy apply` would do: the new state, and one readable line per change.
public struct SetupPlan: Sendable {
    public var changes: [String]
    public var groups: [RepositoryGroup]
    public var repositories: [RepositoryConfig]
    public var machines: [Machine]
    /// Rows the plan creates; the caller checks each path is a git working tree before applying.
    public var addedRepositories: [RepositoryConfig]
}

/// Turns a setup file into a new state, without side effects.
///
/// - Groups and machines match by name, repositories by machine and canonical path; anything
///   unmatched is created. Paths on another machine must already be absolute and resolved.
/// - A field left out of the file keeps its current value (or the default for something new).
/// - A listed path that Diffy shows as a discovered worktree is tracked separately.
/// - A listed repository moves to its listed group, with its worktrees.
/// - Listed groups and repositories take the file's order, among the slots they already hold,
///   so anything unlisted stays where it is.
/// - Nothing is removed unless `prune` is set: then groups the file doesn't list, and
///   repositories missing from a group that lists its repositories, stop being tracked
///   (nothing on disk changes).
public enum SetupPlanner {
    public static func plan(
        _ document: SetupDocument,
        groups currentGroups: [RepositoryGroup],
        repositories currentRepositories: [RepositoryConfig],
        machines currentMachines: [Machine] = [],
        prune: Bool
    ) throws -> SetupPlan {
        var changes: [String] = []
        var machines = currentMachines
        for setup in document.machines ?? [] {
            let name = try MachineSpec.name(setup.name)
            let address = try MachineSpec.address(setup.address)
            if let index = machines.firstIndex(where: { ControlSelection.folded($0.name) == ControlSelection.folded(name) }) {
                guard machines[index].address != address else { continue }
                machines[index].address = address
                changes.append("Connect to machine \(name) at \(address)")
            } else {
                machines.append(Machine(name: name, address: address))
                changes.append("Add machine \(name) (\(address))")
            }
        }
        try validate(document, machines: machines)

        var groups = currentGroups
        var repositories = currentRepositories
        var added: [RepositoryConfig] = []
        var listedGroupIDs: [UUID] = []
        var listedRepositoryIDs: [UUID: [UUID]] = [:]

        for setupGroup in document.groups {
            let name = setupGroup.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = ControlSelection.folded(name)
            let groupIndex: Int
            if let existing = groups.indices.first(where: {
                ControlSelection.folded(groups[$0].name) == key && !listedGroupIDs.contains(groups[$0].id)
            }) {
                groupIndex = existing
            } else {
                groups.append(RepositoryGroup(name: name))
                groupIndex = groups.count - 1
                changes.append("Create group \"\(name)\"")
            }
            let groupID = groups[groupIndex].id
            listedGroupIDs.append(groupID)
            changes += try update(&groups[groupIndex], from: setupGroup)

            guard let setupRepositories = setupGroup.repositories else { continue }
            var listed: [UUID] = []
            for setupRepository in setupRepositories {
                let (path, machineID) = try place(setupRepository, machines: machines)
                let location = locationKey(path, on: machineID)

                if let index = repositories.firstIndex(where: { $0.locationKey == location }) {
                    let row = repositories[index]
                    if row.isAutoManaged || row.parentRepositoryID != nil {
                        repositories[index].origin = repositories.first { $0.id == row.parentRepositoryID }?.origin
                        repositories[index].isAutoManaged = false
                        repositories[index].parentRepositoryID = nil
                        repositories[index].groupID = groupID
                        changes.append("Track worktree \(row.displayName) separately in \"\(name)\"")
                    } else if row.groupID != groupID {
                        repositories[index].groupID = groupID
                        for child in repositories.indices where repositories[child].parentRepositoryID == row.id {
                            repositories[child].groupID = groupID
                        }
                        changes.append("Move \(row.displayName) to \"\(name)\"")
                    }
                    changes += try update(&repositories[index], from: setupRepository)
                    listed.append(row.id)
                } else {
                    var row = RepositoryConfig(
                        displayName: URL(fileURLWithPath: path).lastPathComponent,
                        path: path,
                        machineID: machineID,
                        groupID: groupID
                    )
                    let fieldLines = try update(&row, from: setupRepository)
                    repositories.append(row)
                    added.append(row)
                    listed.append(row.id)
                    changes.append("Add \(ControlSelection.reference(to: row, machines: machines)) to \"\(name)\"")
                    changes += fieldLines
                }
            }
            listedRepositoryIDs[groupID] = listed
        }

        if prune {
            for group in groups where !listedGroupIDs.contains(group.id) {
                let count = repositories.filter { $0.groupID == group.id && !$0.isAutoManaged }.count
                repositories.removeAll { $0.groupID == group.id }
                changes.append("Remove group \"\(group.name)\"" + (count > 0 ? " and stop tracking its \(count) \(count == 1 ? "repository" : "repositories")" : ""))
            }
            groups.removeAll { !listedGroupIDs.contains($0.id) }

            // Only groups that list their repositories prune them.
            let listed = Set(listedRepositoryIDs.values.flatMap { $0 })
            let unlisted = repositories.filter {
                !$0.isAutoManaged && $0.parentRepositoryID == nil && !listed.contains($0.id)
                    && listedRepositoryIDs[$0.groupID] != nil
            }
            for row in unlisted {
                repositories.removeAll { $0.id == row.id || $0.parentRepositoryID == row.id }
                changes.append("Stop tracking \(row.displayName) (\(ControlSelection.reference(to: row, machines: machines)))")
            }

            // Like groups, machines are only pruned by a file that lists some.
            if let listed = document.machines.map({ Set($0.map { ControlSelection.folded($0.name) }) }) {
                for machine in machines where !listed.contains(ControlSelection.folded(machine.name))
                    && !repositories.contains(where: { $0.machineID == machine.id }) {
                    machines.removeAll { $0.id == machine.id }
                    changes.append("Remove machine \(machine.name)")
                }
            }
        }

        let reorderedGroups = permute(groups, into: listedGroupIDs)
        if reorderedGroups.map(\.id) != groups.map(\.id) {
            groups = reorderedGroups
            changes.append("Order groups: " + listedGroupIDs.compactMap { id in groups.first { $0.id == id }?.name }.joined(separator: ", "))
        }
        for groupID in listedGroupIDs {
            guard let listed = listedRepositoryIDs[groupID],
                  let reordered = RepositoryOrdering.reorder(repositories, siblings: listed),
                  reordered != repositories
            else { continue }
            repositories = reordered
            let name = groups.first { $0.id == groupID }?.name ?? ""
            changes.append("Order repositories in \"\(name)\": " + listed.compactMap { id in repositories.first { $0.id == id }?.displayName }.joined(separator: ", "))
        }

        return SetupPlan(changes: changes, groups: groups, repositories: repositories, machines: machines, addedRepositories: added)
    }

    // MARK: - Validation

    /// Where a listed repository is: its path and, off this Mac, its machine.
    private static func place(_ repository: SetupRepository, machines: [Machine]) throws -> (path: String, machineID: UUID?) {
        guard let name = repository.machine else { return (expanded(repository.path), nil) }
        let machine = try ControlSelection.machine(name, in: machines)
        return (machine.expanded(repository.path), machine.id)
    }

    private static func validate(_ document: SetupDocument, machines: [Machine]) throws {
        guard document.version == SetupDocument.currentVersion else {
            throw ControlError(.invalid, "This setup file is version \(document.version); this Diffy reads version \(SetupDocument.currentVersion).")
        }
        var groupNames = Set<String>()
        var paths = Set<String>()
        for group in document.groups {
            let name = try TextSpec.plain(group.name, what: "A group name").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw ControlError(.invalid, "Every group needs a name.") }
            guard groupNames.insert(ControlSelection.folded(name)).inserted else {
                throw ControlError(.invalid, "The file lists the group \"\(name)\" twice.")
            }
            for repository in group.repositories ?? [] {
                _ = try TextSpec.plain(repository.path, what: "A repository path")
                _ = try TextSpec.plain(repository.name ?? "", what: "A repository name")
                let (path, machineID) = try place(repository, machines: machines)
                guard path.hasPrefix("/") else {
                    throw ControlError(.invalid, "Repository paths must be absolute (or start with ~): \"\(repository.path)\" in \"\(name)\".")
                }
                guard paths.insert(locationKey(path, on: machineID)).inserted else {
                    throw ControlError(.invalid, "The file lists \(repository.path) twice.")
                }
            }
        }
    }

    static func expanded(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return expanded }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    // MARK: - Field updates

    private static func update(_ group: inout RepositoryGroup, from setup: SetupGroup) throws -> [String] {
        let context = "group \"\(setup.name)\""
        var lines: [String] = []
        var colors = group.diffColors
        do {
            if let color = setup.color { colors.badgeBackgroundHex = try ColorSpec.badgeColor(color) }
            if let color = setup.additionColor { colors.additionHex = try ColorSpec.diffColor(color, systemDefault: DiffColors.default.additionHex) }
            if let color = setup.removalColor { colors.removalHex = try ColorSpec.diffColor(color, systemDefault: DiffColors.default.removalHex) }
        } catch let error as ControlError {
            throw ControlError(error.code, "In \(context): \(error.message)")
        }
        if colors.badgeBackgroundHex != group.diffColors.badgeBackgroundHex {
            lines.append("Set \(context) color to \(colors.badgeBackgroundHex ?? "none")")
        }
        if colors.additionHex != group.diffColors.additionHex || colors.removalHex != group.diffColors.removalHex {
            lines.append("Set \(context) diff colors to \(colors.additionHex) / \(colors.removalHex)")
        }
        group.diffColors = colors

        let label: BadgeLabel?
        do {
            label = try LabelSpec.apply(text: setup.label, position: setup.labelPosition, to: group.badgeLabel)
        } catch let error as ControlError {
            throw ControlError(error.code, "In \(context): \(error.message)")
        }
        if label != group.badgeLabel {
            lines.append(label.map { "Set \(context) label to \($0.text) (\($0.position.rawValue))" } ?? "Clear \(context) label")
            group.badgeLabel = label
        }

        if let hidden = setup.hidden, hidden != group.isHidden {
            lines.append(hidden ? "Hide \(context) from the menu bar" : "Show \(context) in the menu bar")
            group.isHidden = hidden
        }
        return lines
    }

    private static func update(_ repository: inout RepositoryConfig, from setup: SetupRepository) throws -> [String] {
        var lines: [String] = []
        do {
            if let name = setup.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name != repository.displayName {
                lines.append("Rename \(repository.displayName) to \(name)")
                repository.displayName = name
            }
            if let count = setup.countInTotals, count == repository.isHidden {
                lines.append(count ? "Count \(repository.displayName) in its group's totals" : "Stop counting \(repository.displayName) in its group's totals")
                repository.isHidden = !count
            }
            if let editorValue = setup.editor {
                let editor = try EditorSpec.parse(editorValue)
                if editor != repository.editor {
                    lines.append("Open \(repository.displayName) files with \(EditorSpec.string(for: editor))")
                    repository.editor = editor
                }
            }
            if let limit = setup.recentCommitLimit {
                let validated = try CommitLimitSpec.validate(limit)
                if validated != repository.recentCommitLimit {
                    lines.append("Show \(validated) recent commits for \(repository.displayName)")
                    repository.recentCommitLimit = validated
                }
            }
            if let separate = setup.separate, separate != repository.isKeptSeparate {
                lines.append(separate ? "Show \(repository.displayName) as its own project" : "Show \(repository.displayName) with its project's other checkouts")
                repository.isKeptSeparate = separate
            }
            if let hidden = setup.hiddenWorktrees {
                let dismissals = hidden.map { DismissedWorktree(path: repository.machineID == nil ? expanded($0.path) : $0.path, branch: $0.branch) }
                if dismissals != repository.dismissedWorktrees {
                    lines.append("Set hidden worktrees under \(repository.displayName): \(dismissals.isEmpty ? "none" : dismissals.map(\.path).joined(separator: ", "))")
                    repository.dismissedWorktrees = dismissals
                }
            }
        } catch let error as ControlError {
            throw ControlError(error.code, "In \(repository.path): \(error.message)")
        }
        return lines
    }

    /// Put the elements with `orderedIDs` in that order, within the slots they already hold.
    static func permute(_ groups: [RepositoryGroup], into orderedIDs: [UUID]) -> [RepositoryGroup] {
        let indexByID = Dictionary(groups.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let slots = orderedIDs.compactMap { indexByID[$0] }
        var result = groups
        for (slot, index) in zip(slots.sorted(), slots) {
            result[slot] = groups[index]
        }
        return result
    }
}
