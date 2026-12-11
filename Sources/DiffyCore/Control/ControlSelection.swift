import Foundation

/// Resolves the names and paths a command uses to the rows they mean. Never guesses: a name
/// that matches more than one row is an error listing the candidates.
public enum ControlSelection {
    public static func repository(_ ref: RepositoryRef, in repositories: [RepositoryConfig]) throws -> RepositoryConfig {
        switch ref {
        case .path(let path):
            let canonical = canonicalPath(path)
            if let match = repositories.first(where: { canonicalPath($0.path) == canonical }) {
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
            let candidates = matches.map { "  \($0.displayName)  \($0.path)" }.joined(separator: "\n")
            throw ControlError(.ambiguous, "\"\(name)\" matches \(matches.count) repositories; use a path instead:\n\(candidates)")
        }
    }

    public static func group(_ ref: GroupRef, groups: [RepositoryGroup], repositories: [RepositoryConfig]) throws -> RepositoryGroup {
        switch ref {
        case .repository(let repositoryRef):
            let repository = try repository(repositoryRef, in: repositories)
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
