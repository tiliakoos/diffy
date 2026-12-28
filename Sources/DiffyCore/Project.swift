import Foundation

/// Every checkout of one project in a group, on any machine, shown as one entry.
///
/// Rows belong together when their `origin` matches: clones, worktrees, and the same repository
/// on this Mac and elsewhere. A row without an origin, or one the user keeps separate, is a
/// project of its own. Discovered worktrees always follow their repository.
public struct Project: Identifiable, Hashable, Sendable {
    public let name: String
    /// The rows the user added, in display order.
    public let roots: [RepositoryConfig]
    /// Each root followed by its worktrees.
    public let checkouts: [RepositoryConfig]

    public var id: UUID { roots[0].id }

    private init(roots: [RepositoryConfig], children: [UUID: [RepositoryConfig]]) {
        self.roots = roots
        checkouts = roots.flatMap { [$0] + (children[$0.id] ?? []) }
        // Checkouts are often named after what they're for ("app-staging"), so the one that
        // carries the repository's own name speaks for all of them.
        let repositoryName = roots[0].origin.map { ($0 as NSString).lastPathComponent }
        let speaker = roots.first { $0.displayName.lowercased() == repositoryName } ?? roots[0]
        name = speaker.displayName
    }

    /// The projects in one group's rows. A project sits where its first row does.
    public static func projects(in rows: [RepositoryConfig]) -> [Project] {
        let children = Dictionary(grouping: rows.filter { $0.parentRepositoryID != nil }) { $0.parentRepositoryID! }
        var order: [String] = []
        var roots: [String: [RepositoryConfig]] = [:]
        for row in rows where row.parentRepositoryID == nil {
            let key = row.isKeptSeparate ? row.id.uuidString : row.origin ?? row.id.uuidString
            if roots[key] == nil { order.append(key) }
            roots[key, default: []].append(row)
        }
        return order.compactMap { roots[$0] }.map { Project(roots: $0, children: children) }
    }
}

/// Reduces a remote's URL to what identifies the project: `me/app` for
/// `git@github.com:me/app.git`, `https://token@github.com/Me/app` and `ssh://git@host:22/me/app`.
public enum OriginURL {
    /// Nil when there is nothing to compare, such as a relative path. The host is kept only when
    /// the path alone says too little (`host/app`): SSH host aliases make it differ between
    /// machines. User names, passwords and tokens never survive.
    public static func identity(_ url: String) -> String? {
        var rest = url.trimmingCharacters(in: .whitespacesAndNewlines)
        var host = ""
        if let scheme = rest.range(of: "://") {
            rest = String(rest[scheme.upperBound...])
            let slash = rest.firstIndex(of: "/") ?? rest.endIndex
            host = String(rest[..<slash])
            rest = String(rest[slash...])
        } else if let colon = rest.firstIndex(of: ":"), !rest[..<colon].contains("/") {
            host = String(rest[..<colon])
            rest = String(rest[rest.index(after: colon)...])
        } else if !rest.hasPrefix("/") {
            return nil
        }
        host = host.split(separator: "@").last.map(String.init) ?? ""
        host = host.split(separator: ":").first.map(String.init) ?? ""

        var parts = rest.split(separator: "/").map { $0.lowercased() }
        if let last = parts.last, last.hasSuffix(".git") { parts[parts.count - 1] = String(last.dropLast(4)) }
        parts.removeAll(where: \.isEmpty)
        guard !parts.isEmpty else { return nil }
        if parts.count == 1, !host.isEmpty { parts.insert(host.lowercased(), at: 0) }
        return parts.joined(separator: "/")
    }
}
