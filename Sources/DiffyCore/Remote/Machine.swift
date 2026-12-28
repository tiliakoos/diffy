import Foundation

/// Another computer whose repositories Diffy shows, reached over the user's own SSH setup.
public struct Machine: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    /// Shown next to its repositories and used in `NAME:/path` references.
    public var name: String
    /// What `ssh` is given: `user@host`, a host, an alias from the SSH config, or an `ssh://` URL.
    public var address: String
    /// The home folder there, learned on connecting; expands and abbreviates `~`.
    public var home: String?

    public init(id: UUID = UUID(), name: String, address: String, home: String? = nil) {
        self.id = id
        self.name = name
        self.address = address
        self.home = home
    }

    public func expanded(_ path: String) -> String {
        guard let home, path == "~" || path.hasPrefix("~/") else { return path }
        return home + path.dropFirst()
    }

    public func abbreviated(_ path: String) -> String {
        guard let home, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}

/// What makes two rows the same checkout: the canonical path on this Mac, or the machine and the
/// path there. The same path on two machines is two checkouts.
public func locationKey(_ path: String, on machineID: UUID?) -> String {
    machineID.map { "\($0.uuidString):\(path)" } ?? canonicalPath(path)
}

extension RepositoryConfig {
    public var locationKey: String { DiffyCore.locationKey(path, on: machineID) }
}

public enum MachineSpec {
    /// The host's first label ("build-box" for `me@build-box.example.com`), or a whole IP address.
    public static func defaultName(for address: String) -> String {
        var host = address
        if let scheme = host.range(of: "://") { host = String(host[scheme.upperBound...]) }
        host = String(host.split(separator: "@").last ?? "")
        if host.filter({ $0 == ":" }).count == 1 { host = String(host.prefix { $0 != ":" }) }
        if host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) {
            return host.replacingOccurrences(of: ":", with: "-")
        }
        return String(host.prefix { $0 != "." })
    }

    public static func name(_ raw: String) throws -> String {
        let name = try TextSpec.plain(raw, what: "A machine name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains(where: { $0.isWhitespace || $0 == ":" || $0 == "/" }),
              !name.hasPrefix("-"), !name.hasPrefix("~")
        else {
            throw ControlError(.invalid, "A machine name is one word without : or /, because it goes in front of paths (NAME:~/code/app).")
        }
        return name
    }

    /// The address becomes an argument of `ssh`, so nothing that reads as an option gets through.
    public static func address(_ raw: String) throws -> String {
        let address = try TextSpec.plain(raw, what: "A machine address").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !address.hasPrefix("-"), !address.contains(where: \.isWhitespace) else {
            throw ControlError(.invalid, "A machine address is what you would type after ssh: user@host or an alias from your SSH config.")
        }
        return address
    }
}
