import DiffyCore
import Foundation
import os

/// Answers the `diffy` command-line tool. Every change goes through the same `DiffyStore`
/// methods the window uses, so the CLI gets the same rules and the UI updates live.
///
/// Requests arrive on a background queue and run here on the main actor; git (validation,
/// history) runs in detached tasks so the menu bar never waits on it.
@MainActor
final class ControlService {
    private let store: DiffyStore
    private let launchAtLogin: LaunchAtLoginController?
    private let gitClient: GitClient
    private let defaults: UserDefaults
    private var server: ControlServer?
    private let logger = Logger(subsystem: "com.nickt.diffy", category: "control")

    /// How long `status` and the commands that add rows wait for Diffy to finish reading them.
    var refreshWait: TimeInterval = 10

    init(
        store: DiffyStore,
        launchAtLogin: LaunchAtLoginController? = nil,
        gitClient: GitClient = GitClient(),
        defaults: UserDefaults = .standard
    ) {
        self.store = store
        self.launchAtLogin = launchAtLogin
        self.gitClient = gitClient
        self.defaults = defaults
    }

    func start(socketPath: String = ControlProtocol.socketPath()) {
        let server = ControlServer(socketPath: socketPath) { [weak self] data in
            guard let self else { return Data() }
            return await self.respond(to: data)
        }
        do {
            try server.start()
            self.server = server
            logger.info("Listening on \(socketPath, privacy: .public)")
        } catch {
            logger.error("No CLI socket: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        server?.stop()
        server = nil
    }

    // MARK: - Requests

    func respond(to data: Data) async -> Data {
        let response: ControlResponse
        do {
            let request: ControlRequest
            do {
                request = try ControlCoding.decoder().decode(ControlRequest.self, from: data)
            } catch {
                throw ControlError(.protocolMismatch, "Diffy couldn't read the request. The diffy command and the app may be from different versions; reinstall or restart Diffy.")
            }
            guard request.protocolVersion == ControlProtocol.version else {
                throw ControlError(.protocolMismatch, "The diffy command speaks protocol \(request.protocolVersion), the app \(ControlProtocol.version). Quit Diffy and open it again, or update both.")
            }
            response = ControlResponse(result: try await execute(request.command))
        } catch let error as ControlError {
            response = ControlResponse(error: error)
        } catch {
            response = ControlResponse(error: ControlError(.failed, error.localizedDescription))
        }
        return (try? ControlCoding.encoder().encode(response)) ?? Data()
    }

    func execute(_ command: ControlCommand) async throws -> ControlResult {
        switch command {
        case .status(let query): .status(try await status(query))
        case .listGroups: .groups(groupInfos())
        case .listRepositories(let group): .repositories(try repositoryInfos(in: group))
        case .history(let ref, let limit, let sha): .history(try await history(ref, limit: limit, sha: sha))

        case .createGroup(let name, let changes): .change(try createGroup(name, changes: changes))
        case .updateGroup(let ref, let changes): .change(try updateGroup(ref, changes: changes))
        case .removeGroup(let ref, let choice): .change(try removeGroup(ref, choice: choice))
        case .orderGroups(let refs): .change(try orderGroups(refs))

        case .addRepository(let path, let destination, let name): .change(try await addRepository(path, destination: destination, name: name))
        case .updateRepository(let ref, let changes): .change(try updateRepository(ref, changes: changes))
        case .moveRepository(let ref, let destination): .change(try moveRepository(ref, destination: destination))
        case .removeRepository(let ref): .change(try removeRepository(ref))
        case .orderRepositories(let refs): .change(try orderRepositories(refs))

        case .trackWorktree(let ref, let destination): .change(try trackWorktree(ref, destination: destination))
        case .stopTrackingWorktree(let ref): .change(try stopTrackingWorktree(ref))
        case .restoreWorktree(let path): .change(try restoreWorktree(path))

        case .getSettings: .settings(settings())
        case .updateSettings(let changes): .settings(try updateSettings(changes))

        case .exportSetup: .setup(SetupDocument(groups: store.groups, repositories: store.repositories))
        case .applySetup(let document, let dryRun, let prune): .plan(try await apply(document, dryRun: dryRun, prune: prune))
        }
    }

    // MARK: - Reading

    private func status(_ query: StatusQuery) async throws -> StatusReport {
        var groups: [RepositoryGroup]
        var onlyRepository: RepositoryConfig?

        if query.all {
            groups = store.groups
        } else if let ref = query.repository {
            let repository = try repository(ref)
            onlyRepository = repository
            groups = store.groups.filter { $0.id == repository.groupID }
        } else if let ref = query.group {
            groups = [try group(ref)]
        } else if let path = query.currentRepositoryPath,
                  let here = try? ControlSelection.repository(.path(path), in: store.repositories) {
            groups = store.groups.filter { $0.id == here.groupID }
        } else {
            groups = store.groups
        }

        let groupIDs = Set(groups.map(\.id))
        let inScope: () -> [UUID] = { [store] in
            store.repositories.filter { row in
                guard groupIDs.contains(row.groupID) else { return false }
                guard let only = onlyRepository else { return true }
                return row.id == only.id || row.parentRepositoryID == only.id
            }.map(\.id)
        }
        if query.refresh {
            inScope().forEach(store.refresh(repositoryID:))
        }
        await store.waitForRefreshes(of: inScope, timeout: refreshWait)

        // Re-read after waiting: a group may have gone while the refreshes ran.
        groups = store.groups.filter { groupIDs.contains($0.id) }
        let scope = Set(inScope())
        return StatusReport(groups: groups.map { group in
            let totals = store.aggregateVisibleTotals(groupID: group.id)
            let rows = store.orderedRepositories(in: group.id, includeHidden: true).filter { scope.contains($0.id) }
            return GroupStatus(
                group: groupInfo(group),
                added: totals.added,
                removed: totals.removed,
                repositories: rows.map { row in
                    RepositoryStatus(
                        repository: row,
                        summary: store.summaries[row.id],
                        parentName: row.parentRepositoryID.flatMap { id in store.repositories.first { $0.id == id }?.displayName },
                        pending: store.isRefreshing(row.id),
                        includeFiles: query.includeFiles
                    )
                }
            )
        })
    }

    private func groupInfos() -> [GroupInfo] {
        store.groups.map(groupInfo)
    }

    private func groupInfo(_ group: RepositoryGroup) -> GroupInfo {
        let position = (store.groups.firstIndex { $0.id == group.id } ?? 0) + 1
        return GroupInfo(group: group, position: position, repositories: store.repositories)
    }

    private func repositoryInfo(_ repository: RepositoryConfig) -> RepositoryInfo {
        RepositoryInfo(repository: repository, groups: store.groups, repositories: store.repositories)
    }

    private func repositoryInfos(in groupRef: GroupRef?) throws -> [RepositoryInfo] {
        let groups = try groupRef.map { [try group($0)] } ?? store.groups
        return groups.flatMap { store.orderedRepositories(in: $0.id, includeHidden: true) }.map(repositoryInfo)
    }

    private func history(_ ref: RepositoryRef, limit: Int?, sha: String?) async throws -> HistoryReport {
        let repository = try repository(ref)
        let limit = try CommitLimitSpec.validate(limit ?? repository.recentCommitLimit)
        let client = gitClient
        let commits = try await Task.detached(priority: .userInitiated) {
            try client.recentCommits(repository, limit: limit)
        }.value

        guard let sha else {
            return HistoryReport(repositoryName: repository.displayName, path: repository.path, limit: limit, commits: commits)
        }
        // Only hex goes to git, and only a commit the list already holds: nothing a user types
        // can become a git option.
        let wanted = sha.lowercased()
        guard (4...40).contains(wanted.count), wanted.allSatisfy(\.isHexDigit) else {
            throw ControlError(.invalid, "\"\(sha)\" isn't a commit SHA (4–40 hex digits).")
        }
        let matches = commits.filter { $0.sha.lowercased().hasPrefix(wanted) }
        guard let commit = matches.first else {
            throw ControlError(.notFound, "\(sha) isn't among the last \(limit) commits of \(repository.displayName); raise --limit (up to 20).")
        }
        guard matches.count == 1 else {
            throw ControlError(.ambiguous, "\(sha) matches \(matches.count) commits; use more digits.")
        }
        let files = try await Task.detached(priority: .userInitiated) {
            try client.commitDetails(repository, sha: commit.sha)
        }.value
        return HistoryReport(repositoryName: repository.displayName, path: repository.path, limit: limit, commits: commits, sha: commit.sha, files: files)
    }

    // MARK: - Groups

    private func createGroup(_ rawName: String, changes: GroupChanges) throws -> ChangeReport {
        let name = try groupName(rawName)
        guard !store.groups.contains(where: { ControlSelection.folded($0.name) == ControlSelection.folded(name) }) else {
            throw ControlError(.invalid, "A group named \"\(name)\" already exists.")
        }
        let update = try groupUpdate(for: RepositoryGroup(name: name), changes: changes)
        let group = store.addGroup(name: name)
        apply(update, to: group.id)
        return ChangeReport(message: "Created group \"\(name)\".", groups: [groupInfo(current(group))])
    }

    private func updateGroup(_ ref: GroupRef, changes: GroupChanges) throws -> ChangeReport {
        guard !changes.isEmpty else {
            throw ControlError(.invalid, "Nothing to change. Pass --name, --color, --additions-color, --removals-color, --label, --label-position or --hidden.")
        }
        let group = try group(ref)
        if let name = changes.name {
            let name = try groupName(name)
            if store.groups.contains(where: { $0.id != group.id && ControlSelection.folded($0.name) == ControlSelection.folded(name) }) {
                throw ControlError(.invalid, "Another group is already named \"\(name)\".")
            }
        }
        let update = try groupUpdate(for: group, changes: changes)
        apply(update, to: group.id)
        let updated = current(group)
        return ChangeReport(message: "Updated group \"\(updated.name)\".", groups: [groupInfo(updated)])
    }

    private func removeGroup(_ ref: GroupRef, choice: GroupRemovalChoice) throws -> ChangeReport {
        let group = try group(ref)
        let count = store.repositories.filter { $0.groupID == group.id && !$0.isAutoManaged }.count
        switch choice {
        case .keepRepositories:
            store.removeGroup(group.id, mode: .dissolveIntoStandalone)
            return ChangeReport(
                message: "Removed group \"\(group.name)\"." + (count > 0 ? " Its \(count) \(count == 1 ? "repository is" : "repositories are each") now in a group of its own." : ""),
                groups: groupInfos()
            )
        case .removeRepositories:
            store.removeGroup(group.id, mode: .deleteRepos)
            return ChangeReport(
                message: count == 0
                    ? "Removed group \"\(group.name)\"."
                    : "Removed group \"\(group.name)\" and stopped tracking its \(count) \(count == 1 ? "repository" : "repositories"). Nothing on disk changed.",
                groups: groupInfos()
            )
        }
    }

    private func orderGroups(_ refs: [GroupRef]) throws -> ChangeReport {
        let ids = try refs.map { try group($0).id }
        guard Set(ids).count == ids.count else { throw ControlError(.invalid, "A group is listed twice.") }
        store.reorderGroups(ids)
        return ChangeReport(message: "Menu bar order: " + store.groups.map(\.name).joined(separator: ", ") + ".", groups: groupInfos())
    }

    private struct GroupUpdate {
        var name: String
        var colors: DiffColors
        var label: BadgeLabel?
        var hidden: Bool
    }

    /// Validate every field first, so a bad value changes nothing.
    private func groupUpdate(for group: RepositoryGroup, changes: GroupChanges) throws -> GroupUpdate {
        var update = GroupUpdate(name: group.name, colors: group.diffColors, label: group.badgeLabel, hidden: group.isHidden)
        if let name = changes.name { update.name = try groupName(name) }
        if let color = changes.color { update.colors.badgeBackgroundHex = try ColorSpec.badgeColor(color) }
        if let color = changes.additionColor { update.colors.additionHex = try ColorSpec.diffColor(color, systemDefault: DiffColors.default.additionHex) }
        if let color = changes.removalColor { update.colors.removalHex = try ColorSpec.diffColor(color, systemDefault: DiffColors.default.removalHex) }
        update.label = try LabelSpec.apply(text: changes.label, position: changes.labelPosition, to: group.badgeLabel)
        if let hidden = changes.hidden { update.hidden = hidden }
        return update
    }

    private func apply(_ update: GroupUpdate, to groupID: UUID) {
        store.renameGroup(groupID, to: update.name)
        store.updateGroupColors(groupID, diffColors: update.colors)
        store.updateGroupBadgeLabel(groupID, badgeLabel: update.label)
        store.setGroupHidden(groupID, isHidden: update.hidden)
    }

    private func groupName(_ raw: String) throws -> String {
        let name = try TextSpec.plain(raw, what: "A group name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ControlError(.invalid, "A group needs a name.") }
        return name
    }

    private func current(_ group: RepositoryGroup) -> RepositoryGroup {
        store.groups.first { $0.id == group.id } ?? group
    }

    // MARK: - Repositories

    private func addRepository(_ rawPath: String, destination: DestinationRef, name: String?) async throws -> ChangeReport {
        let path = try TextSpec.plain(rawPath, what: "A path")
        let displayName = try name.map { try repositoryName($0) }
        let existing = store.repositories.first { canonicalPath($0.path) == canonicalPath(path) }
        if let existing, !existing.isAutoManaged {
            let group = store.groups.first { $0.id == existing.groupID }?.name ?? ""
            throw ControlError(.invalid, "\(existing.displayName) is already tracked, in \"\(group)\". Use `diffy repo move` to change its group.")
        }
        if existing == nil {
            let client = gitClient
            do {
                try await Task.detached(priority: .userInitiated) { try client.validateRepository(path: path) }.value
            } catch {
                throw ControlError(.invalid, "\(path) isn't a git working tree.")
            }
        }

        let (storeDestination, newGroupName) = try resolve(destination)
        let row: RepositoryConfig
        do {
            row = try store.insertRepository(
                path: path,
                destination: storeDestination,
                newGroupName: newGroupName,
                displayName: displayName,
                validated: true
            )
        } catch let error as StoreError {
            throw ControlError(.invalid, error.message)
        }

        await store.waitForRefreshes(of: { [store] in
            store.repositories.filter { $0.id == row.id || $0.parentRepositoryID == row.id }.map(\.id)
        }, timeout: refreshWait)

        let added = store.repositories.first { $0.id == row.id } ?? row
        let groupName = store.groups.first { $0.id == added.groupID }?.name ?? ""
        let worktrees = store.repositories.filter { $0.parentRepositoryID == row.id }
        var message = existing == nil
            ? "Added \(added.displayName) to \"\(groupName)\"."
            : "Tracking worktree \(added.displayName) separately in \"\(groupName)\"."
        if !worktrees.isEmpty {
            message += " Found \(worktrees.count) worktree\(worktrees.count == 1 ? "" : "s") under it: " + worktrees.map(\.displayName).joined(separator: ", ") + "."
        }
        return ChangeReport(
            message: message,
            groups: store.groups.filter { $0.id == added.groupID }.map(groupInfo),
            repositories: ([added] + worktrees).map(repositoryInfo)
        )
    }

    private func updateRepository(_ ref: RepositoryRef, changes: RepositoryChanges) throws -> ChangeReport {
        guard !changes.isEmpty else {
            throw ControlError(.invalid, "Nothing to change. Pass --name, --count-in-totals, --editor or --commit-limit.")
        }
        let repository = try repository(ref)
        let name = try changes.name.map { try repositoryName($0) }
        if name != nil, repository.isAutoManaged {
            throw ControlError(.invalid, "\(repository.displayName) is a discovered worktree, named after its branch. Track it separately first (`diffy worktree track`).")
        }
        let editor = try changes.editor.map { try EditorSpec.parse($0) }
        let limit = try changes.recentCommitLimit.map { try CommitLimitSpec.validate($0) }

        if let name { store.renameRepository(repository.id, to: name) }
        if let count = changes.countInTotals { store.setHidden(repository.id, isHidden: !count) }
        if let editor { store.updateEditor(for: repository, editor: editor) }
        if let limit { store.updateRecentCommitLimit(for: repository.id, limit: limit) }

        let updated = store.repositories.first { $0.id == repository.id } ?? repository
        return ChangeReport(message: "Updated \(updated.displayName).", repositories: [repositoryInfo(updated)])
    }

    private func moveRepository(_ ref: RepositoryRef, destination: DestinationRef) throws -> ChangeReport {
        let repository = try repository(ref)
        if let parentID = repository.parentRepositoryID {
            let parent = store.repositories.first { $0.id == parentID }?.displayName ?? "its repository"
            throw ControlError(.invalid, "\(repository.displayName) is a worktree under \(parent) and moves with it. To give it its own row, use `diffy worktree track`.")
        }
        let groupID: UUID
        switch destination {
        case .group(let groupRef):
            groupID = try group(groupRef).id
            guard groupID != repository.groupID else {
                return ChangeReport(message: "\(repository.displayName) is already in that group.", repositories: [repositoryInfo(repository)])
            }
        case .newGroup(let name):
            groupID = store.addGroup(name: try groupName(name ?? repository.displayName)).id
        }
        store.moveRepository(repository.id, toGroup: groupID)
        let moved = store.repositories.first { $0.id == repository.id } ?? repository
        let worktrees = store.repositories.filter { $0.parentRepositoryID == repository.id }
        let groupName = store.groups.first { $0.id == groupID }?.name ?? ""
        return ChangeReport(
            message: "Moved \(moved.displayName) to \"\(groupName)\"" + (worktrees.isEmpty ? "." : " with its \(worktrees.count) worktree\(worktrees.count == 1 ? "" : "s")."),
            groups: store.groups.filter { $0.id == groupID }.map(groupInfo),
            repositories: ([moved] + worktrees).map(repositoryInfo)
        )
    }

    private func removeRepository(_ ref: RepositoryRef) throws -> ChangeReport {
        let repository = try repository(ref)
        if repository.isAutoManaged {
            throw ControlError(.invalid, "\(repository.displayName) is a discovered worktree. Use `diffy worktree stop` to hide it (removing it from disk is left to git).")
        }
        let worktrees = store.repositories.filter { $0.parentRepositoryID == repository.id }.count
        store.removeRepository(repository)
        return ChangeReport(message: "Stopped tracking \(repository.displayName)" + (worktrees > 0 ? " and its \(worktrees) worktree\(worktrees == 1 ? "" : "s")" : "") + ". Nothing on disk changed.")
    }

    private func orderRepositories(_ refs: [RepositoryRef]) throws -> ChangeReport {
        let rows = try refs.map { try repository($0) }
        guard rows.count > 1 else { throw ControlError(.invalid, "List at least two repositories in the order you want.") }
        guard Set(rows.map(\.id)).count == rows.count else { throw ControlError(.invalid, "A repository is listed twice.") }
        guard rows.allSatisfy({ $0.groupID == rows[0].groupID && $0.parentRepositoryID == rows[0].parentRepositoryID }) else {
            throw ControlError(.invalid, "Only repositories side by side can be ordered: all in one group, or all worktrees of one repository.")
        }
        store.reorderSiblings(rows.map(\.id))
        let ordered = store.orderedRepositories(in: rows[0].groupID, includeHidden: true)
        return ChangeReport(message: "Order: " + ordered.filter { $0.parentRepositoryID == rows[0].parentRepositoryID }.map(\.displayName).joined(separator: ", ") + ".", repositories: ordered.map(repositoryInfo))
    }

    private func repositoryName(_ raw: String) throws -> String {
        let name = try TextSpec.plain(raw, what: "A repository name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ControlError(.invalid, "A name can't be blank.") }
        return name
    }

    // MARK: - Worktrees

    private func trackWorktree(_ ref: RepositoryRef, destination: DestinationRef) throws -> ChangeReport {
        let repository = try repository(ref)
        guard repository.isAutoManaged else {
            throw ControlError(.invalid, "\(repository.displayName) already has its own row. Use `diffy repo move` to change its group.")
        }
        let (storeDestination, newGroupName) = try resolve(destination)
        let promoted: RepositoryConfig
        do {
            promoted = try store.promoteWorktree(repositoryID: repository.id, destination: storeDestination, newGroupName: newGroupName)
        } catch let error as StoreError {
            throw ControlError(.invalid, error.message)
        }
        let groupName = store.groups.first { $0.id == promoted.groupID }?.name ?? ""
        return ChangeReport(
            message: "Tracking \(promoted.displayName) separately in \"\(groupName)\".",
            groups: store.groups.filter { $0.id == promoted.groupID }.map(groupInfo),
            repositories: [repositoryInfo(promoted)]
        )
    }

    private func stopTrackingWorktree(_ ref: RepositoryRef) throws -> ChangeReport {
        let repository = try repository(ref)
        guard repository.isAutoManaged else {
            throw ControlError(.invalid, "\(repository.displayName) isn't a discovered worktree. Use `diffy repo remove` to stop tracking it.")
        }
        store.dismissWorktree(repositoryID: repository.id)
        return ChangeReport(message: "Hid worktree \(repository.displayName). Bring it back with `diffy worktree restore \(repository.path)`.")
    }

    private func restoreWorktree(_ rawPath: String) throws -> ChangeReport {
        let path = try TextSpec.plain(rawPath, what: "A path")
        let wanted = canonicalPath(path)
        for row in store.repositories {
            if let dismissal = row.dismissedWorktrees.first(where: { canonicalPath($0.path) == wanted }) {
                store.restoreWorktree(dismissal, from: row.id)
                return ChangeReport(message: "Showing the worktree at \(dismissal.path) under \(row.displayName) again.", repositories: [repositoryInfo(row)])
            }
        }
        throw ControlError(.notFound, "No hidden worktree at \(path). `diffy repos` lists hidden worktrees under each repository.")
    }

    // MARK: - Settings

    private func settings() -> SettingsInfo {
        launchAtLogin?.refresh()
        let appearance = defaults.string(forKey: GlassPrefs.modeKey) == AppearanceMode.appleGlass.rawValue ? "glass" : "standard"
        return SettingsInfo(
            interface: Interface(rawValue: defaults.string(forKey: Interface.key) ?? "")?.rawValue ?? Interface.modern.rawValue,
            appearance: appearance,
            launchAtLogin: launchAtLogin?.isEnabled ?? false,
            launchAtLoginError: launchAtLogin?.lastError,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            stateFile: store.storageFileURL.path
        )
    }

    private func updateSettings(_ changes: SettingsChanges) throws -> SettingsInfo {
        guard !changes.isEmpty else {
            throw ControlError(.invalid, "Nothing to change. Pass --interface, --appearance or --launch-at-login.")
        }
        let interface = try changes.interface.map { value -> Interface in
            guard let interface = Interface(rawValue: value.lowercased()) else {
                throw ControlError(.invalid, "Interface is modern or classic.")
            }
            return interface
        }
        let appearance = try changes.appearance.map { value -> AppearanceMode in
            switch value.lowercased() {
            case "standard": return .standard
            case "glass", "appleglass", "apple-glass": return .appleGlass
            default: throw ControlError(.invalid, "Appearance is standard or glass.")
            }
        }
        if let interface { defaults.set(interface.rawValue, forKey: Interface.key) }
        if let appearance { defaults.set(appearance.rawValue, forKey: GlassPrefs.modeKey) }
        if let enabled = changes.launchAtLogin {
            guard let launchAtLogin else { throw ControlError(.failed, "Launch at login isn't available.") }
            launchAtLogin.setEnabled(enabled)
            if let error = launchAtLogin.lastError {
                throw ControlError(.failed, "Couldn't change Launch at Login: \(error) (it works when Diffy runs from /Applications).")
            }
        }
        return settings()
    }

    // MARK: - Setup files

    private func apply(_ document: SetupDocument, dryRun: Bool, prune: Bool) async throws -> ApplyReport {
        var plan = try SetupPlanner.plan(document, groups: store.groups, repositories: store.repositories, prune: prune)
        if dryRun || plan.changes.isEmpty {
            return ApplyReport(dryRun: dryRun, changes: plan.changes)
        }

        let paths = plan.addedRepositories.map(\.path)
        let client = gitClient
        let invalid = await Task.detached(priority: .userInitiated) {
            paths.filter { (try? client.validateRepository(path: $0)) == nil }
        }.value
        guard invalid.isEmpty else {
            throw ControlError(.invalid, "Not git working trees, so nothing was applied:\n" + invalid.map { "  \($0)" }.joined(separator: "\n"))
        }

        // The setup may have changed while git ran; plan again and apply only if nothing new
        // needs checking.
        plan = try SetupPlanner.plan(document, groups: store.groups, repositories: store.repositories, prune: prune)
        guard Set(plan.addedRepositories.map(\.path)).isSubset(of: Set(paths)) else {
            throw ControlError(.failed, "Diffy's setup changed while checking the file; run the command again.")
        }
        guard !plan.changes.isEmpty else { return ApplyReport(dryRun: false, changes: []) }

        store.replaceConfiguration(groups: plan.groups, repositories: plan.repositories)
        await store.waitForRefreshes(of: { [store] in store.repositories.map(\.id) }, timeout: refreshWait)
        return ApplyReport(dryRun: false, changes: plan.changes)
    }

    // MARK: - Resolution

    private func repository(_ ref: RepositoryRef) throws -> RepositoryConfig {
        try ControlSelection.repository(ref, in: store.repositories)
    }

    private func group(_ ref: GroupRef) throws -> RepositoryGroup {
        try ControlSelection.group(ref, groups: store.groups, repositories: store.repositories)
    }

    private func resolve(_ destination: DestinationRef) throws -> (RepositoryDestination, String?) {
        switch destination {
        case .group(let ref):
            return (.existingGroup(try group(ref).id), nil)
        case .newGroup(let name):
            return (.newGroup, try name.map(groupName))
        }
    }
}
