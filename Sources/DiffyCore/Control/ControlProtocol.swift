import Foundation

/// The local protocol between the `diffy` command-line tool and the running app.
///
/// The CLI connects to a Unix domain socket the app owns, writes one JSON `ControlRequest`,
/// closes its write side and reads one JSON `ControlResponse` until the app closes the
/// connection. The app is the only writer of `repositories.json`; the CLI never touches it.
public enum ControlProtocol {
    /// Bumped when a request or response stops decoding across versions. The app refuses
    /// requests from another version, so a stale CLI or app fails with a clear message.
    public static let version = 1

    /// Overrides `~/Library/Application Support/Diffy` for both the app and the CLI, so a dev
    /// build can run against a copy of the settings.
    public static let supportDirectoryEnvironmentKey = "DIFFY_SUPPORT_DIR"
    /// Overrides the socket path (default: `diffy.sock` in the support directory).
    public static let socketPathEnvironmentKey = "DIFFY_SOCKET"

    public static let stateFileName = "repositories.json"
    public static let socketFileName = "diffy.sock"

    /// Largest request or response either side accepts.
    public static let maxMessageBytes = 8 * 1024 * 1024

    public static func supportDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment[supportDirectoryEnvironmentKey], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diffy", isDirectory: true)
    }

    public static func stateFileURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        supportDirectory(environment: environment).appendingPathComponent(stateFileName)
    }

    public static func socketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let override = environment[socketPathEnvironmentKey], !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        return supportDirectory(environment: environment).appendingPathComponent(socketFileName).path
    }

    /// True when either override is set: the CLI then never launches the installed app.
    public static func hasOverride(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        [supportDirectoryEnvironmentKey, socketPathEnvironmentKey].contains { !(environment[$0] ?? "").isEmpty }
    }
}

// MARK: - References

/// How a command names a repository row. The CLI turns `.`, relative paths and the current
/// directory into absolute paths before sending, so the app only sees these two forms.
public enum RepositoryRef: Codable, Hashable, Sendable {
    /// An absolute path: the row whose canonical path matches.
    case path(String)
    /// A display name (case-insensitive) or a row id.
    case name(String)
    /// `MACHINE:PATH`: an absolute path, or one starting with `~`, on another machine.
    case remote(machine: String, path: String)
}

/// How a command names a group.
public enum GroupRef: Codable, Hashable, Sendable {
    /// A group name (case-insensitive) or a group id.
    case name(String)
    /// The group of a repository row, as `diffy group set` uses inside a repository.
    case repository(RepositoryRef)
}

/// Where a repository goes when it is added, moved or tracked separately.
public enum DestinationRef: Codable, Hashable, Sendable {
    case group(GroupRef)
    /// A new group, named `name` or after the repository when nil.
    case newGroup(name: String?)
}

// MARK: - Commands

public struct StatusQuery: Codable, Hashable, Sendable {
    public var group: GroupRef?
    public var repository: RepositoryRef?
    /// The repository the CLI was run in, if any. Used only when nothing else narrows the query.
    public var currentRepositoryPath: String?
    public var all: Bool
    public var includeFiles: Bool
    public var refresh: Bool

    public init(
        group: GroupRef? = nil,
        repository: RepositoryRef? = nil,
        currentRepositoryPath: String? = nil,
        all: Bool = false,
        includeFiles: Bool = false,
        refresh: Bool = false
    ) {
        self.group = group
        self.repository = repository
        self.currentRepositoryPath = currentRepositoryPath
        self.all = all
        self.includeFiles = includeFiles
        self.refresh = refresh
    }
}

public struct GroupChanges: Codable, Hashable, Sendable {
    public var name: String?
    /// Badge color: a hex or color name, or `none` for no pill.
    public var color: String?
    /// Addition color: a hex or color name, or `system` for the adaptive green.
    public var additionColor: String?
    /// Removal color: a hex or color name, or `system` for the adaptive red.
    public var removalColor: String?
    /// One or two characters (one emoji counts as one), or `none` to clear.
    public var label: String?
    public var labelPosition: String?
    public var hidden: Bool?

    public init(
        name: String? = nil,
        color: String? = nil,
        additionColor: String? = nil,
        removalColor: String? = nil,
        label: String? = nil,
        labelPosition: String? = nil,
        hidden: Bool? = nil
    ) {
        self.name = name
        self.color = color
        self.additionColor = additionColor
        self.removalColor = removalColor
        self.label = label
        self.labelPosition = labelPosition
        self.hidden = hidden
    }

    public var isEmpty: Bool { self == GroupChanges() }
}

public struct RepositoryChanges: Codable, Hashable, Sendable {
    public var name: String?
    public var countInTotals: Bool?
    /// `default`, `app:<bundle id>` or `command:<shell command>`.
    public var editor: String?
    public var recentCommitLimit: Int?
    /// Show it as a project of its own instead of with its other checkouts.
    public var separate: Bool?

    public init(name: String? = nil, countInTotals: Bool? = nil, editor: String? = nil, recentCommitLimit: Int? = nil, separate: Bool? = nil) {
        self.name = name
        self.countInTotals = countInTotals
        self.editor = editor
        self.recentCommitLimit = recentCommitLimit
        self.separate = separate
    }

    public var isEmpty: Bool { self == RepositoryChanges() }
}

public enum GroupRemovalChoice: String, Codable, Hashable, Sendable {
    /// Each repository becomes its own group.
    case keepRepositories
    /// The repositories stop being tracked (nothing on disk changes).
    case removeRepositories
}

public struct SettingsChanges: Codable, Hashable, Sendable {
    public var interface: String?
    public var appearance: String?
    public var launchAtLogin: Bool?

    public init(interface: String? = nil, appearance: String? = nil, launchAtLogin: Bool? = nil) {
        self.interface = interface
        self.appearance = appearance
        self.launchAtLogin = launchAtLogin
    }

    public var isEmpty: Bool { self == SettingsChanges() }
}

public enum ControlCommand: Codable, Hashable, Sendable {
    case status(StatusQuery)
    case listGroups
    case listRepositories(group: GroupRef?)
    case history(repository: RepositoryRef, limit: Int?, sha: String?)

    case createGroup(name: String, changes: GroupChanges)
    case updateGroup(GroupRef, changes: GroupChanges)
    case removeGroup(GroupRef, choice: GroupRemovalChoice)
    case orderGroups([GroupRef])

    /// `machine` names the machine `path` is on; nil is this Mac.
    case addRepository(path: String, machine: String? = nil, destination: DestinationRef, name: String?)
    case updateRepository(RepositoryRef, changes: RepositoryChanges)
    case moveRepository(RepositoryRef, destination: DestinationRef)
    case removeRepository(RepositoryRef)
    case orderRepositories([RepositoryRef])

    case trackWorktree(RepositoryRef, destination: DestinationRef)
    case stopTrackingWorktree(RepositoryRef)
    case restoreWorktree(path: String, machine: String? = nil)

    case listMachines
    case addMachine(address: String, name: String?)
    case updateMachine(String, name: String?, address: String?)
    case removeMachine(String, removeRepositories: Bool)
    /// Look for repositories on a machine.
    case scanMachine(String)

    case getSettings
    case updateSettings(SettingsChanges)

    case exportSetup
    case applySetup(SetupDocument, dryRun: Bool, prune: Bool)
}

public struct ControlRequest: Codable, Sendable {
    public var protocolVersion: Int
    public var command: ControlCommand

    public init(command: ControlCommand, protocolVersion: Int = ControlProtocol.version) {
        self.protocolVersion = protocolVersion
        self.command = command
    }
}

// MARK: - Responses

public struct ControlError: Error, Codable, Hashable, Sendable, LocalizedError {
    public enum Code: String, Codable, Sendable {
        /// The request named something that doesn't exist.
        case notFound
        /// A name matched more than one group or repository.
        case ambiguous
        /// The request is well-formed but not allowed (bad color, wrong kind of row…).
        case invalid
        /// The app and the CLI speak different protocol versions.
        case protocolMismatch
        /// Anything else: git failed, the file couldn't be saved.
        case failed
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

public enum ControlResult: Codable, Sendable {
    case status(StatusReport)
    case groups([GroupInfo])
    case repositories([RepositoryInfo])
    case history(HistoryReport)
    case change(ChangeReport)
    case settings(SettingsInfo)
    case setup(SetupDocument)
    case plan(ApplyReport)
    case machines([MachineInfo])
    case machine(MachineReport)
}

public struct ControlResponse: Codable, Sendable {
    public var result: ControlResult?
    public var error: ControlError?

    public init(result: ControlResult) {
        self.result = result
        self.error = nil
    }

    public init(error: ControlError) {
        self.result = nil
        self.error = error
    }
}

public enum ControlCoding {
    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
