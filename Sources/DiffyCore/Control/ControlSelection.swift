import Foundation

/// Resolves the names and paths a command uses to the rows they mean. Never guesses: a name
/// that matches more than one row is an error listing the candidates.
public enum ControlSelection {
    public static func repository(_ ref: RepositoryRef, in repositories: [RepositoryConfig], machines: [Machine] = []) throws -> RepositoryConfig {
        switch ref {
        case .remote(let machineName, let path):
            let machine = try machine(machineName, in: machines)
            let location = locationKey(machine.expanded(path), on: machine.id)
            if let match = repositories.first(where: { $0.locationKey == location }) {
                return match
            }
            let reference = "\(machine.name):\(path)"
            throw ControlError(.notFound, "Diffy doesn't track \(reference). Add it with `diffy repo add \(shellQuoted(reference))`.")

        case .path(let path):
            let canonical = canonicalPath(path)
            if let match = repositories.first(where: { $0.locationKey == canonical }) {
                return match
            }
            throw ControlError(.notFound, "Diffy doesn't track \(path). Add it with `diffy repo add \(shellQuoted(path))`.")

        case .name(let name):
            if let id = UUID(uuidString: name), let match = repositories.first(where: { $0.id == id }) {
                return match
            }
            let key = folded(name)
            let matches = repositories.filter { folded($0.displayName) == key }
            if matches.count == 1 { return matches[0] }
            if matches.isEmpty {
                throw ControlError(.notFound, "No repository named \"\(name)\". `diffy repos` lists them.")
            }
            let candidates = matches.map { "  \($0.displayName)  \(reference(to: $0, machines: machines))" }.joined(separator: "\n")
            throw ControlError(.ambiguous, "\"\(name)\" matches \(matches.count) repositories; use a path instead:\n\(candidates)")
        }
    }

    public static func group(_ ref: GroupRef, groups: [RepositoryGroup], repositories: [RepositoryConfig], machines: [Machine] = []) throws -> RepositoryGroup {
        switch ref {
        case .repository(let repositoryRef):
            let repository = try repository(repositoryRef, in: repositories, machines: machines)
            guard let group = groups.first(where: { $0.id == repository.groupID }) else {
                throw ControlError(.notFound, "\(repository.displayName) has no group.")
            }
            return group

        case .name(let name):
            if let id = UUID(uuidString: name), let match = groups.first(where: { $0.id == id }) {
                return match
            }
            let key = folded(name)
            let matches = groups.filter { folded($0.name) == key }
            if matches.count == 1 { return matches[0] }
            if matches.isEmpty {
                throw ControlError(.notFound, "No group named \"\(name)\". `diffy groups` lists them.")
            }
            let ids = matches.map { "  \($0.id.uuidString)" }.joined(separator: "\n")
            throw ControlError(.ambiguous, "\(matches.count) groups are named \"\(name)\"; use an id instead:\n\(ids)")
        }
    }

    public static func machine(_ name: String, in machines: [Machine]) throws -> Machine {
        let key = folded(name)
        if let match = machines.first(where: { folded($0.name) == key || $0.id.uuidString == name }) { return match }
        throw ControlError(.notFound, "No machine named \"\(name)\". `diffy machines` lists them; `diffy machine add user@host` adds one.")
    }

    /// The path as commands take it back: `NAME:/path` on another machine.
    public static func reference(to repository: RepositoryConfig, machines: [Machine]) -> String {
        machines.first { $0.id == repository.machineID }.map { "\($0.name):\(repository.path)" } ?? repository.path
    }

    /// Case- and accent-insensitive, surrounding spaces ignored.
    public static func folded(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    static func shellQuoted(_ value: String) -> String {
        value.contains(where: { $0 == " " || $0 == "'" || $0 == "\"" })
            ? "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
            : value
    }
}

/// The working tree a directory belongs to, found the way git does it: the nearest ancestor
/// (or the directory itself) holding a `.git` folder or, for linked worktrees and
/// submodules, a `.git` file. Reads the file system only; runs no git.
public enum WorkingTreeRoot {
    public static func containing(_ path: String, fileManager: FileManager = .default) -> String? {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        while true {
            if fileManager.fileExists(atPath: url.appendingPathComponent(".git").path) {
                return url.path
            }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { return nil }
            url = parent
        }
    }
}
