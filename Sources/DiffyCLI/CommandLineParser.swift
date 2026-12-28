import DiffyCore
import Foundation

/// What one run of `diffy` asks for.
enum Invocation: Equatable {
    case request(ControlCommand)
    /// `apply` reads its file before the request is built; `-` is stdin.
    case apply(source: String, dryRun: Bool, prune: Bool)
    case export(output: String?)
    case help(topic: String?)
    case version
}

struct ParsedCommandLine: Equatable {
    var invocation: Invocation
    var json: Bool
    var noLaunch: Bool
}

struct UsageError: Error, Equatable, CustomStringConvertible {
    var message: String
    /// The command whose usage to show after the message.
    var topic: String?

    var description: String { message }
}

/// Turns `diffy` arguments into a request. Repository arguments that look like paths (`.`,
/// `..`, anything with a `/` or starting with `~`) are made absolute against the working
/// directory; anything else is a name. A command that takes a repository and gets none uses
/// the repository the working directory is in.
struct CommandLineParser {
    let cwd: String
    /// The working tree containing `cwd`, if any.
    let currentRepository: String?
    /// Finds the working tree a path is in, so `.` from a subfolder means the repository.
    var workingTreeRoot: (String) -> String? = { WorkingTreeRoot.containing($0) }

    func parse(_ arguments: [String]) throws -> ParsedCommandLine {
        var tokens = Tokens(arguments)
        let json = tokens.takeFlag("--json")
        let noLaunch = tokens.takeFlag("--no-launch")
        if tokens.takeFlag("--help") || tokens.takeFlag("-h") {
            let topic = tokens.remainingPositionals().joined(separator: " ")
            return ParsedCommandLine(invocation: .help(topic: topic.isEmpty ? nil : topic), json: json, noLaunch: noLaunch)
        }
        if tokens.takeFlag("--version") {
            return ParsedCommandLine(invocation: .version, json: json, noLaunch: noLaunch)
        }
        guard let verb = tokens.nextPositional() else {
            return ParsedCommandLine(invocation: .help(topic: nil), json: json, noLaunch: noLaunch)
        }
        let invocation = try parse(verb: verb, &tokens)
        return ParsedCommandLine(invocation: invocation, json: json, noLaunch: noLaunch)
    }

    private func parse(verb: String, _ tokens: inout Tokens) throws -> Invocation {
        switch verb {
        case "status", "st":
            let group = try tokens.takeValue("--group")
            let all = tokens.takeFlag("--all")
            let files = tokens.takeFlag("--files")
            let refresh = tokens.takeFlag("--refresh")
            let repository = tokens.nextPositional().map(repositoryRef)
            try tokens.finish(topic: "status")
            return .request(.status(StatusQuery(
                group: group.map(GroupRef.name),
                repository: repository,
                currentRepositoryPath: currentRepository,
                all: all,
                includeFiles: files,
                refresh: refresh
            )))

        case "groups":
            try tokens.finish(topic: "groups")
            return .request(.listGroups)

        case "repos", "repositories":
            let group = try tokens.takeValue("--group")
            try tokens.finish(topic: "repos")
            return .request(.listRepositories(group: group.map(GroupRef.name)))

        case "history", "log":
            let limit = try tokens.takeValue("--limit").map { try integer($0, flag: "--limit", topic: "history") }
            let sha = try tokens.takeValue("--sha")
            let repository = try tokens.nextPositional().map(repositoryRef) ?? hereRepository(topic: "history")
            try tokens.finish(topic: "history")
            return .request(.history(repository: repository, limit: limit, sha: sha))

        case "machines":
            try tokens.finish(topic: "machines")
            return .request(.listMachines)

        case "machine":
            return try parseMachine(&tokens)
        case "group":
            return try parseGroup(&tokens)
        case "repo", "repository":
            return try parseRepository(&tokens)
        case "worktree", "wt":
            return try parseWorktree(&tokens)

        case "settings":
            let interface = try tokens.takeValue("--interface")
            let appearance = try tokens.takeValue("--appearance")
            let launch = try tokens.takeValue("--launch-at-login").map { try boolean($0, flag: "--launch-at-login", topic: "settings") }
            try tokens.finish(topic: "settings")
            let changes = SettingsChanges(interface: interface, appearance: appearance, launchAtLogin: launch)
            return .request(changes.isEmpty ? .getSettings : .updateSettings(changes))

        case "export":
            let output = try tokens.takeValue("--output") ?? tokens.takeValue("-o")
            try tokens.finish(topic: "export")
            return .export(output: output.map(absolute))

        case "apply":
            let dryRun = tokens.takeFlag("--dry-run")
            let prune = tokens.takeFlag("--prune")
            guard let source = tokens.nextPositional() else {
                throw UsageError(message: "apply needs a setup file (or - for stdin).", topic: "apply")
            }
            try tokens.finish(topic: "apply")
            return .apply(source: source == "-" ? "-" : absolute(source), dryRun: dryRun, prune: prune)

        case "help":
            let topic = tokens.remainingPositionals().joined(separator: " ")
            return .help(topic: topic.isEmpty ? nil : topic)

        case "version":
            return .version

        default:
            throw UsageError(message: "Unknown command \"\(verb)\".", topic: nil)
        }
    }

    private func parseGroup(_ tokens: inout Tokens) throws -> Invocation {
        guard let action = tokens.nextPositional() else {
            throw UsageError(message: "group needs an action: create, set, remove or order.", topic: "group")
        }
        switch action {
        case "create", "add", "new":
            let changes = try groupChanges(&tokens, topic: "group create")
            guard let name = tokens.nextPositional() else {
                throw UsageError(message: "group create needs a name.", topic: "group create")
            }
            try tokens.finish(topic: "group create")
            return .request(.createGroup(name: name, changes: changes))

        case "set", "update", "edit":
            let changes = try groupChanges(&tokens, topic: "group set")
            let group = try tokens.nextPositional().map(GroupRef.name) ?? hereGroup(topic: "group set")
            try tokens.finish(topic: "group set")
            return .request(.updateGroup(group, changes: changes))

        case "remove", "rm", "delete":
            let keep = tokens.takeFlag("--keep-repos")
            let remove = tokens.takeFlag("--remove-repos")
            guard let name = tokens.nextPositional() else {
                throw UsageError(message: "group remove needs a group name.", topic: "group remove")
            }
            try tokens.finish(topic: "group remove")
            guard keep != remove else {
                throw UsageError(message: "Say what happens to its repositories: --keep-repos (each gets its own group) or --remove-repos (stop tracking them).", topic: "group remove")
            }
            return .request(.removeGroup(.name(name), choice: keep ? .keepRepositories : .removeRepositories))

        case "order", "reorder":
            let names = tokens.remainingPositionals()
            try tokens.finish(topic: "group order")
            guard names.count > 1 else {
                throw UsageError(message: "group order needs the groups in the order you want.", topic: "group order")
            }
            return .request(.orderGroups(names.map(GroupRef.name)))

        default:
            throw UsageError(message: "Unknown group action \"\(action)\".", topic: "group")
        }
    }

    private func parseRepository(_ tokens: inout Tokens) throws -> Invocation {
        guard let action = tokens.nextPositional() else {
            throw UsageError(message: "repo needs an action: add, set, move, remove or order.", topic: "repo")
        }
        switch action {
        case "add":
            let destination = try destination(&tokens, topic: "repo add") ?? .newGroup(name: nil)
            let name = try tokens.takeValue("--name")
            let argument = tokens.nextPositional()
            try tokens.finish(topic: "repo add")
            if let argument, let (machine, path) = Self.remote(argument) {
                return .request(.addRepository(path: path, machine: machine, destination: destination, name: name))
            }
            guard let path = argument.map(repositoryPath) ?? currentRepository else {
                throw UsageError(message: "Not inside a git repository; pass the path to add.", topic: "repo add")
            }
            return .request(.addRepository(path: path, machine: nil, destination: destination, name: name))

        case "set", "update", "edit":
            let name = try tokens.takeValue("--name")
            let count = try tokens.takeValue("--count-in-totals").map { try boolean($0, flag: "--count-in-totals", topic: "repo set") }
            let editor = try tokens.takeValue("--editor")
            let limit = try tokens.takeValue("--commit-limit").map { try integer($0, flag: "--commit-limit", topic: "repo set") }
            let separate = try tokens.takeValue("--separate").map { try boolean($0, flag: "--separate", topic: "repo set") }
            let repository = try tokens.nextPositional().map(repositoryRef) ?? hereRepository(topic: "repo set")
            try tokens.finish(topic: "repo set")
            return .request(.updateRepository(repository, changes: RepositoryChanges(name: name, countInTotals: count, editor: editor, recentCommitLimit: limit, separate: separate)))

        case "move", "mv":
            guard let destination = try destination(&tokens, topic: "repo move") else {
                throw UsageError(message: "Say where: --group NAME or --new-group NAME.", topic: "repo move")
            }
            let repository = try tokens.nextPositional().map(repositoryRef) ?? hereRepository(topic: "repo move")
            try tokens.finish(topic: "repo move")
            return .request(.moveRepository(repository, destination: destination))

        case "remove", "rm":
            let repository = try tokens.nextPositional().map(repositoryRef) ?? hereRepository(topic: "repo remove")
            try tokens.finish(topic: "repo remove")
            return .request(.removeRepository(repository))

        case "order", "reorder":
            let names = tokens.remainingPositionals()
            try tokens.finish(topic: "repo order")
            guard names.count > 1 else {
                throw UsageError(message: "repo order needs the repositories in the order you want.", topic: "repo order")
            }
            return .request(.orderRepositories(names.map(repositoryRef)))

        default:
            throw UsageError(message: "Unknown repo action \"\(action)\".", topic: "repo")
        }
    }

    private func parseWorktree(_ tokens: inout Tokens) throws -> Invocation {
        guard let action = tokens.nextPositional() else {
            throw UsageError(message: "worktree needs an action: track, stop or restore.", topic: "worktree")
        }
        switch action {
        case "track":
            let destination = try destination(&tokens, topic: "worktree track") ?? .newGroup(name: nil)
            let repository = try tokens.nextPositional().map(repositoryRef) ?? hereRepository(topic: "worktree track")
            try tokens.finish(topic: "worktree track")
            return .request(.trackWorktree(repository, destination: destination))

        case "stop", "hide", "untrack":
            let repository = try tokens.nextPositional().map(repositoryRef) ?? hereRepository(topic: "worktree stop")
            try tokens.finish(topic: "worktree stop")
            return .request(.stopTrackingWorktree(repository))

        case "restore", "show":
            guard let argument = tokens.nextPositional() else {
                throw UsageError(message: "worktree restore needs the worktree's path.", topic: "worktree restore")
            }
            try tokens.finish(topic: "worktree restore")
            if let (machine, path) = Self.remote(argument) {
                return .request(.restoreWorktree(path: path, machine: machine))
            }
            return .request(.restoreWorktree(path: absolute(argument), machine: nil))

        default:
            throw UsageError(message: "Unknown worktree action \"\(action)\".", topic: "worktree")
        }
    }

    private func parseMachine(_ tokens: inout Tokens) throws -> Invocation {
        guard let action = tokens.nextPositional() else {
            throw UsageError(message: "machine needs an action: add, repos, set or remove.", topic: "machine")
        }
        func machineName(_ topic: String) throws -> String {
            guard let name = tokens.nextPositional() else {
                throw UsageError(message: "\(topic) needs a machine's name.", topic: topic)
            }
            try tokens.finish(topic: topic)
            return name
        }
        switch action {
        case "add":
            let name = try tokens.takeValue("--name")
            guard let address = tokens.nextPositional() else {
                throw UsageError(message: "machine add needs an address: user@host or an alias from your SSH config.", topic: "machine add")
            }
            try tokens.finish(topic: "machine add")
            return .request(.addMachine(address: address, name: name))

        case "repos", "scan":
            return .request(.scanMachine(try machineName("machine repos")))

        case "set", "update", "edit":
            let newName = try tokens.takeValue("--name")
            let address = try tokens.takeValue("--address")
            return .request(.updateMachine(try machineName("machine set"), name: newName, address: address))

        case "remove", "rm":
            let removeRepositories = tokens.takeFlag("--remove-repos")
            return .request(.removeMachine(try machineName("machine remove"), removeRepositories: removeRepositories))

        default:
            throw UsageError(message: "Unknown machine action \"\(action)\".", topic: "machine")
        }
    }

    // MARK: - Pieces

    /// `NAME:/path` or `NAME:~/path`: a path on another machine, which only that machine can check.
    static func remote(_ argument: String) -> (machine: String, path: String)? {
        guard let colon = argument.firstIndex(of: ":") else { return nil }
        let name = argument[..<colon]
        let path = argument[argument.index(after: colon)...]
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix("~"), path.hasPrefix("/") || path.hasPrefix("~") else { return nil }
        return (String(name), String(path))
    }

    private func groupChanges(_ tokens: inout Tokens, topic: String) throws -> GroupChanges {
        var changes = GroupChanges()
        changes.name = try tokens.takeValue("--name")
        changes.color = try tokens.takeValue("--color")
        changes.additionColor = try tokens.takeValue("--additions-color")
        changes.removalColor = try tokens.takeValue("--removals-color")
        changes.label = try tokens.takeValue("--label")
        changes.labelPosition = try tokens.takeValue("--label-position")
        let hidden = tokens.takeFlag("--hidden")
        let visible = tokens.takeFlag("--visible")
        if hidden && visible {
            throw UsageError(message: "Pick one of --hidden and --visible.", topic: topic)
        }
        changes.hidden = hidden ? true : (visible ? false : nil)
        return changes
    }

    private func destination(_ tokens: inout Tokens, topic: String) throws -> DestinationRef? {
        let group = try tokens.takeValue("--group")
        let newGroup = try tokens.takeValue("--new-group")
        switch (group, newGroup) {
        case (.some, .some):
            throw UsageError(message: "Pick one of --group and --new-group.", topic: topic)
        case (.some(let name), nil):
            return .group(.name(name))
        case (nil, .some(let name)):
            return .newGroup(name: name)
        case (nil, nil):
            return nil
        }
    }

    func repositoryRef(_ argument: String) -> RepositoryRef {
        if let (machine, path) = Self.remote(argument) { return .remote(machine: machine, path: path) }
        if argument == "." || argument == ".." || argument.contains("/") || argument.hasPrefix("~") {
            return .path(repositoryPath(argument))
        }
        return .name(argument)
    }

    /// An absolute path, moved up to the root of the working tree it is in.
    func repositoryPath(_ argument: String) -> String {
        let path = absolute(argument)
        return workingTreeRoot(path) ?? path
    }

    private func hereRepository(topic: String) throws -> RepositoryRef {
        guard let currentRepository else {
            throw UsageError(message: "Not inside a git repository; name the repository (or give its path).", topic: topic)
        }
        return .path(currentRepository)
    }

    private func hereGroup(topic: String) throws -> GroupRef {
        guard let currentRepository else {
            throw UsageError(message: "Not inside a git repository; name the group.", topic: topic)
        }
        return .repository(.path(currentRepository))
    }

    func absolute(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded)
            : URL(fileURLWithPath: cwd, isDirectory: true).appendingPathComponent(expanded)
        return url.standardizedFileURL.path
    }

    private func integer(_ value: String, flag: String, topic: String) throws -> Int {
        guard let number = Int(value) else {
            throw UsageError(message: "\(flag) takes a whole number, not \"\(value)\".", topic: topic)
        }
        return number
    }

    private func boolean(_ value: String, flag: String, topic: String) throws -> Bool {
        switch value.lowercased() {
        case "yes", "true", "on", "1": return true
        case "no", "false", "off", "0": return false
        default: throw UsageError(message: "\(flag) takes yes or no, not \"\(value)\".", topic: topic)
        }
    }
}

/// Arguments still to consume. Options are taken by name wherever they appear; what's left
/// are positionals, in order. Everything after `--` is positional.
struct Tokens {
    private var items: [String]
    private var literal: [String]

    init(_ arguments: [String]) {
        if let separator = arguments.firstIndex(of: "--") {
            items = Array(arguments[..<separator])
            literal = Array(arguments[arguments.index(after: separator)...])
        } else {
            items = arguments
            literal = []
        }
    }

    private static func isOption(_ token: String) -> Bool {
        token.hasPrefix("-") && token != "-"
    }

    mutating func takeFlag(_ name: String) -> Bool {
        guard let index = items.firstIndex(of: name) else { return false }
        items.remove(at: index)
        return true
    }

    /// `--name value` or `--name=value`.
    mutating func takeValue(_ name: String) throws -> String? {
        if let index = items.firstIndex(where: { $0.hasPrefix(name + "=") }) {
            let value = String(items[index].dropFirst(name.count + 1))
            items.remove(at: index)
            return value
        }
        guard let index = items.firstIndex(of: name) else { return nil }
        guard index + 1 < items.count, !items[index + 1].hasPrefix("--") else {
            throw UsageError(message: "\(name) needs a value.", topic: nil)
        }
        let value = items[index + 1]
        items.removeSubrange(index...(index + 1))
        return value
    }

    /// The next positional. Commands take their options before their positionals, so an
    /// option's value is never mistaken for one.
    mutating func nextPositional() -> String? {
        if let index = items.firstIndex(where: { !Self.isOption($0) }) {
            return items.remove(at: index)
        }
        return literal.isEmpty ? nil : literal.removeFirst()
    }

    mutating func remainingPositionals() -> [String] {
        var result: [String] = []
        while let next = nextPositional() {
            result.append(next)
        }
        return result
    }

    /// Fail on anything left over.
    func finish(topic: String) throws {
        if let unknown = items.first(where: Self.isOption) {
            throw UsageError(message: "Unknown option \(unknown).", topic: topic)
        }
        if let extra = items.first ?? literal.first {
            throw UsageError(message: "Unexpected argument \"\(extra)\".", topic: topic)
        }
    }
}
