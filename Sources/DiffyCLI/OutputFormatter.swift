import DiffyCore
import Foundation

/// Plain-text output for people. `--json` bypasses this and prints the result itself.
enum OutputFormatter {
    static func text(for result: ControlResult, now: Date = Date()) -> String {
        switch result {
        case .status(let report): status(report, now: now)
        case .groups(let groups): self.groups(groups)
        case .repositories(let repositories): self.repositories(repositories)
        case .history(let history): self.history(history, now: now)
        case .change(let change): change.message
        case .settings(let settings): self.settings(settings)
        case .setup(let document): json(document)
        case .plan(let plan): self.plan(plan)
        case .machines(let machines): self.machines(machines, now: now)
        case .machine(let report): machine(report)
        }
    }

    /// The JSON `--json` prints: the result's payload, without the wire envelope.
    static func json(for result: ControlResult) -> String {
        switch result {
        case .status(let value): json(value)
        case .groups(let value): json(value)
        case .repositories(let value): json(value)
        case .history(let value): json(value)
        case .change(let value): json(value)
        case .settings(let value): json(value)
        case .setup(let value): json(value)
        case .plan(let value): json(value)
        case .machines(let value): json(value)
        case .machine(let value): json(value)
        }
    }

    static func json<T: Encodable>(_ value: T) -> String {
        guard let data = try? ControlCoding.encoder(pretty: true).encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func errorJSON(code: String, message: String) -> String {
        json(["error": ["code": code, "message": message]])
    }

    // MARK: - Status

    static func status(_ report: StatusReport, now: Date) -> String {
        guard !report.groups.isEmpty else {
            return "Diffy tracks no repositories yet. Add one with `diffy repo add`."
        }
        return report.groups.map { group in
            var lines: [String] = []
            var header = group.group.name
            if group.added > 0 || group.removed > 0 { header += "  " + counts(added: group.added, removed: group.removed) }
            if !group.group.visibleInMenuBar { header += "  (hidden from the menu bar)" }
            lines.append(header)
            if group.repositories.isEmpty {
                lines.append("  no repositories")
            }
            let shared = sharedProjects(group.repositories.filter { $0.kind == .repository }.map(\.projectID))
            var currentProject: UUID?
            for row in group.repositories {
                let inProject = row.projectID.map(shared.contains) ?? false
                if inProject, row.projectID != currentProject {
                    let rows = group.repositories.filter { $0.projectID == row.projectID && $0.countInTotals }
                    let added = rows.reduce(0) { $0 + $1.added }, removed = rows.reduce(0) { $0 + $1.removed }
                    lines.append("  \(row.project ?? row.name)" + (added + removed > 0 ? "  " + counts(added: added, removed: removed) : ""))
                }
                currentProject = row.projectID
                let outer = inProject ? "  " : ""
                let indent = outer + (row.kind == .worktree ? "    └ " : "  ")
                var line = indent + row.name
                if let branch = row.branch, branch != row.name {
                    line += " (\(branch))"
                } else if let sha = row.detachedAt {
                    line += " (detached at \(sha))"
                }
                if let machine = row.machine, row.kind == .repository { line += " [\(machine)]" }
                line += "  " + rowState(row, now: now)
                if !row.countInTotals { line += "  [not counted in totals]" }
                lines.append(line)
                for file in row.files ?? [] {
                    let fileIndent = outer + (row.kind == .worktree ? "        " : "      ")
                    var fileLine = fileIndent + file.status.padding(toLength: 10, withPad: " ", startingAt: 0) + file.path
                    if file.binary {
                        fileLine += "  binary"
                    } else if file.tooLarge {
                        fileLine += "  too large to count"
                    } else if file.added > 0 || file.removed > 0 {
                        fileLine += "  " + counts(added: file.added, removed: file.removed)
                    }
                    if file.staged { fileLine += "  staged" }
                    lines.append(fileLine)
                }
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// Projects with more than one repository, which get a line of their own above them.
    private static func sharedProjects(_ ids: [UUID?]) -> Set<UUID> {
        Set(Dictionary(grouping: ids.compactMap { $0 }) { $0 }.filter { $1.count > 1 }.keys)
    }

    private static func rowState(_ row: RepositoryStatus, now: Date) -> String {
        guard row.offline == true else { return readState(row, now: now) }
        let seen = row.lastSeen.map { "offline, last seen \(age($0, now: now)) ago" } ?? "offline"
        return row.pending ? seen : readState(row, now: now) + "  " + seen
    }

    private static func readState(_ row: RepositoryStatus, now: Date) -> String {
        if let error = row.error { return "error: " + (error.split(separator: "\n").first.map(String.init) ?? error) }
        if row.pending { return "reading…" }
        if row.clean { return "✓ clean" }
        let files = "\(row.changedFiles) file\(row.changedFiles == 1 ? "" : "s")"
        var parts: [String]
        if row.added > 0 || row.removed > 0 {
            parts = [counts(added: row.added, removed: row.removed), files]
        } else if row.binaryFiles == row.changedFiles {
            parts = ["\(row.binaryFiles) binary file\(row.binaryFiles == 1 ? "" : "s")"]
        } else {
            parts = [files + " changed, no line counts"]
        }
        if let changed = row.changedAt, now.timeIntervalSince(changed) >= 60 {
            parts.append("changed \(age(changed, now: now)) ago")
        }
        return parts.joined(separator: "  ")
    }

    static func counts(added: Int, removed: Int) -> String {
        "+\(added) -\(removed)"
    }

    // MARK: - Lists

    static func groups(_ groups: [GroupInfo]) -> String {
        guard !groups.isEmpty else { return "No groups yet. Create one with `diffy group create NAME`." }
        let width = groups.map(\.name.count).max() ?? 0
        return groups.map { group in
            var parts = ["\(group.position).", group.name.padding(toLength: width, withPad: " ", startingAt: 0)]
            parts.append(group.visibleInMenuBar ? "visible" : "hidden ")
            parts.append("color " + (group.color ?? "none"))
            if let label = group.label { parts.append("label \(label) (\(group.labelPosition ?? "leading"))") }
            if group.additionColor != "system" || group.removalColor != "system" {
                parts.append("counts \(group.additionColor) / \(group.removalColor)")
            }
            var count = "\(group.repositoryCount) repo\(group.repositoryCount == 1 ? "" : "s")"
            if group.worktreeCount > 0 { count += " + \(group.worktreeCount) worktree\(group.worktreeCount == 1 ? "" : "s")" }
            parts.append(count)
            return parts.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    static func repositories(_ repositories: [RepositoryInfo]) -> String {
        guard !repositories.isEmpty else { return "No repositories." }
        var lines: [String] = []
        var currentGroup: UUID?
        let shared = sharedProjects(repositories.filter { $0.kind == .repository }.map(\.projectID))
        var currentProject: UUID?
        for repository in repositories {
            if repository.groupID != currentGroup {
                if currentGroup != nil { lines.append("") }
                lines.append(repository.groupName)
                currentGroup = repository.groupID
            }
            let inProject = repository.projectID.map(shared.contains) ?? false
            if inProject, repository.projectID != currentProject { lines.append("  \(repository.project ?? repository.name)") }
            currentProject = repository.projectID
            let indent = (inProject ? "  " : "") + (repository.kind == .worktree ? "    └ " : "  ")
            var line = indent + repository.name + "  " + (repository.machine.map { $0 + ":" } ?? "") + repository.path
            if !repository.countInTotals { line += "  [not counted in totals]" }
            if repository.separate == true { line += "  [kept separate]" }
            if repository.kind == .repository {
                if repository.editor != "default" { line += "  editor \(repository.editor)" }
                if repository.recentCommitLimit != RepositoryConfig.defaultRecentCommitLimit { line += "  \(repository.recentCommitLimit) commits" }
            }
            lines.append(line)
            for hidden in repository.hiddenWorktrees {
                lines.append("      hidden worktree: \(hidden.path)" + (hidden.branch.map { " (\($0))" } ?? ""))
            }
        }
        return lines.joined(separator: "\n")
    }

    static func machines(_ machines: [MachineInfo], now: Date) -> String {
        guard !machines.isEmpty else { return "No other machines. Add one with `diffy machine add user@host`." }
        return machines.map { machine in
            var state = machine.status.rawValue
            if machine.status == .connected { state += machine.live ? ", live" : ", checked every 10 s" }
            if let seen = machine.lastSeen, machine.status == .offline { state += ", last seen \(age(seen, now: now)) ago" }
            let count = "\(machine.repositoryCount) repo\(machine.repositoryCount == 1 ? "" : "s")"
            return ["\(machine.name)  \(machine.address)  \(state)  \(count)", machine.error.map { "  " + $0 }]
                .compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    static func machine(_ report: MachineReport) -> String {
        var lines = [report.message] + report.found.map { "  " + $0.reference + ($0.tracked ? "  (tracked)" : "") }
        if let next = report.found.first(where: { !$0.tracked }) {
            lines.append("Add one with `diffy repo add \(next.reference) --group GROUP`.")
        }
        return lines.joined(separator: "\n")
    }

    static func history(_ history: HistoryReport, now: Date) -> String {
        var lines: [String] = []
        if history.commits.isEmpty {
            lines.append("\(history.repositoryName) has no commits yet.")
        } else {
            var header = "\(history.repositoryName): last \(history.commits.count) commit\(history.commits.count == 1 ? "" : "s")"
            if let upstream = history.upstream {
                header += history.unpushedInList > 0 ? ", \(history.unpushedInList) not on \(upstream)" : ", all on \(upstream)"
            } else {
                header += ", no upstream"
            }
            lines.append(header)
            for commit in history.commits {
                let mark = commit.pushed == false ? "↑ " : "  "
                lines.append(mark + commit.shortSHA + "  " + age(commit.date, now: now).padding(toLength: 4, withPad: " ", startingAt: 0) + "  " + commit.subject)
            }
        }
        if let sha = history.sha, let files = history.files {
            lines += ["", "Files in \(sha.prefix(12)):"]
            for file in files {
                var line = "  " + file.status.padding(toLength: 10, withPad: " ", startingAt: 0) + file.path
                if let previous = file.previousPath { line += " (from \(previous))" }
                line += file.binary ? "  binary" : "  " + counts(added: file.added, removed: file.removed)
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    static func settings(_ settings: SettingsInfo) -> String {
        var lines = [
            "interface        \(settings.interface)",
            "appearance       \(settings.appearance)" + (settings.interface == "modern" ? " (applies to the Classic interface)" : ""),
            "launch at login  \(settings.launchAtLogin ? "yes" : "no")",
        ]
        if let error = settings.launchAtLoginError { lines.append("                 \(error)") }
        lines += [
            "app version      \(settings.appVersion)",
            "settings file    \(settings.stateFile)",
        ]
        return lines.joined(separator: "\n")
    }

    static func plan(_ plan: ApplyReport) -> String {
        guard !plan.changes.isEmpty else { return "Nothing to change; Diffy already matches the file." }
        let header = plan.dryRun ? "Would change (dry run, nothing applied):" : "Applied:"
        return ([header] + plan.changes.map { "  • " + $0 }).joined(separator: "\n")
    }

    /// Compact age: 45s, 12m, 3h, 2d, 5w, 4mo, 2y.
    static func age(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86_400: return "\(seconds / 3600)h"
        case ..<(86_400 * 14): return "\(seconds / 86_400)d"
        case ..<(86_400 * 60): return "\(seconds / (86_400 * 7))w"
        case ..<(86_400 * 365): return "\(seconds / (86_400 * 30))mo"
        default: return "\(seconds / (86_400 * 365))y"
        }
    }
}
