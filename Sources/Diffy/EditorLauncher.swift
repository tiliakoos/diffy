import AppKit
import DiffyCore
import Foundation

enum EditorLauncher {
    static func open(file: ChangedFileSummary, in repository: RepositoryConfig, on machine: Machine? = nil, onError: (String) -> Void) {
        guard file.isOpenableFromWorkingTree else { return }
        open(relativePath: file.path, in: repository, on: machine, onError: onError)
    }

    static func openCurrentVersion(path: String, in repository: RepositoryConfig, on machine: Machine? = nil, onError: (String) -> Void) {
        guard currentVersionExists(path: path, in: repository) else { return }
        open(relativePath: path, in: repository, on: machine, onError: onError)
    }

    /// Always true on another machine: only its editor can tell.
    static func currentVersionExists(path: String, in repository: RepositoryConfig) -> Bool {
        repository.machineID != nil || FileManager.default.fileExists(
            atPath: URL(fileURLWithPath: repository.path).appendingPathComponent(path).path
        )
    }

    private static func open(relativePath: String, in repository: RepositoryConfig, on machine: Machine?, onError: (String) -> Void) {
        let fileURL = URL(fileURLWithPath: repository.path).appendingPathComponent(relativePath)
        if repository.machineID != nil {
            openRemote(fileURL, in: repository, on: machine, onError: onError)
            return
        }

        switch repository.editor {
        case .systemDefault:
            NSWorkspace.shared.open(fileURL)
        case .appBundleIdentifier(let bundleIdentifier):
            runOpen(arguments: ["-b", bundleIdentifier, fileURL.path], onError: onError)
        case .command(let command):
            runShell(command: command, fileURL: fileURL, repositoryURL: URL(fileURLWithPath: repository.path), onError: onError)
        }
    }

    /// A file on another machine opens over SSH in an editor that can do that itself.
    private static func openRemote(_ fileURL: URL, in repository: RepositoryConfig, on machine: Machine?, onError: (String) -> Void) {
        if let machine {
            if case .command(let command) = repository.editor, command.contains("{host}") {
                runShell(command: command, fileURL: fileURL, repositoryURL: URL(fileURLWithPath: repository.path), host: machine.address, onError: onError)
                return
            }
            if case .appBundleIdentifier(let bundleIdentifier) = repository.editor,
               let url = remoteURL(fileURL.path, on: machine, bundleIdentifier: bundleIdentifier) {
                NSWorkspace.shared.open(url)
                return
            }
        }
        onError("To open files on \(machine?.name ?? "another machine"), set this repository's editor to VS Code or Cursor, or to a command using {host} and {path}.")
    }

    /// The link VS Code and Cursor open through their Remote-SSH extension.
    static func remoteURL(_ path: String, on machine: Machine, bundleIdentifier: String) -> URL? {
        let schemes = ["com.microsoft.VSCode": "vscode", "com.todesktop.230313mzl4w4u92": "cursor"]
        guard let scheme = schemes[bundleIdentifier] else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "vscode-remote"
        components.path = "/ssh-remote+" + machine.address + path
        return components.url
    }

    private static func runOpen(arguments: [String], onError: (String) -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        do {
            try process.run()
        } catch {
            onError("Couldn't launch the editor: \(error.localizedDescription)")
        }
    }

    private static func runShell(command: String, fileURL: URL, repositoryURL: URL, host: String? = nil, onError: (String) -> Void) {
        guard let expanded = expandedCommand(command, fileURL: fileURL, repositoryURL: repositoryURL, host: host) else {
            onError("Custom editor command rejected: {path}, {repo} and {host} must appear unquoted.")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", expanded]
        do {
            try process.run()
        } catch {
            onError("Couldn't run the custom editor command: \(error.localizedDescription)")
        }
    }

    /// Placeholder escaping is only valid outside quotes — a quoted placeholder neutralizes
    /// the escaping and reopens command injection — so reject those templates outright.
    static func expandedCommand(_ command: String, fileURL: URL, repositoryURL: URL, host: String? = nil) -> String? {
        for placeholder in ["{path}", "{repo}", "{host}"] {
            var searchStart = command.startIndex
            while let range = command.range(of: placeholder, range: searchStart..<command.endIndex) {
                if isInsideQuotes(command, upTo: range.lowerBound) { return nil }
                searchStart = range.upperBound
            }
        }
        let command = host.map { command.replacingOccurrences(of: "{host}", with: shellEscape($0)) } ?? command
        return command
            .replacingOccurrences(of: "{path}", with: shellEscape(fileURL.path))
            .replacingOccurrences(of: "{repo}", with: shellEscape(repositoryURL.path))
    }

    private static func isInsideQuotes(_ command: String, upTo limit: String.Index) -> Bool {
        var inSingle = false
        var inDouble = false
        var index = command.startIndex
        while index < limit {
            let character = command[index]
            let next = command.index(after: index)
            if character == "\\", next < limit {
                index = command.index(after: next)
                continue
            }
            if character == "'", !inDouble {
                inSingle.toggle()
            } else if character == "\"", !inSingle {
                inDouble.toggle()
            }
            index = next
        }
        return inSingle || inDouble
    }

    private static func shellEscape(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
