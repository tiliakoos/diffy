import Foundation

/// Every command, in one place: `diffy help` prints it for people and `diffy help --json`
/// prints it for agents.
struct CommandHelp: Codable, Equatable {
    struct Option: Codable, Equatable {
        var flag: String
        var description: String
    }

    var command: String
    var usage: String
    var summary: String
    var options: [Option]
    var examples: [String]

    init(_ command: String, usage: String, summary: String, options: [(String, String)] = [], examples: [String] = []) {
        self.command = command
        self.usage = usage
        self.summary = summary
        self.options = options.map { Option(flag: $0.0, description: $0.1) }
        self.examples = examples
    }
}

struct HelpDocument: Codable {
    var tool: String
    var about: String
    var notes: [String]
    var globalOptions: [CommandHelp.Option]
    var commands: [CommandHelp]
}

enum HelpCatalog {
    static let about = """
    diffy sets up and reads Diffy, the menu-bar app that shows live diff counts for local git \
    repositories. Everything goes through the running app, so changes show up in the menu bar \
    at once and the app stays the only thing that writes its settings. Diffy never changes \
    your repositories: it only runs read-only git commands. Repositories on other machines can join in over SSH.
    """

    static let notes = [
        "REPO is a repository's name, its id, or a path (anything with a / or starting with ~ or ., like . for the current directory). Left out, it means the repository you're in.",
        "A repository on another machine is NAME:PATH, like build-box:~/code/api, where NAME is what diffy machines lists. Add the machine first (diffy machine add). It needs git and Python 3, and `ssh ADDRESS` must work without a password prompt. Diffy installs nothing there and only reads.",
        "GROUP is a group's name (case-insensitive) or id. Commands that change a group and get none use the group of the repository you're in.",
        "Each repository is in exactly one group, and each visible group is one badge in the menu bar. Worktrees Diffy finds under a repository show beneath it and move with it.",
        "Checkouts of one project in a group (clones, worktrees and copies on other machines with the same origin) are one entry. status and repos name it as project; diffy status NAME covers all its checkouts, and repo set --separate yes gives one checkout an entry of its own.",
        "Colors are a hex (#AF52DE) or a name: red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown, gray, black, white. --color none removes the badge pill; --additions-color/--removals-color system restore the adaptive green and red.",
        "A label is one or two characters or one emoji, shown before (leading) or after (trailing) the counts; --label none clears it.",
        "Add --json to any command for machine-readable output. Errors then print {\"error\": {\"code\", \"message\"}} and the exit code is non-zero (1 Diffy refused, 2 bad arguments, 3 Diffy not reachable).",
        "If Diffy isn't running, diffy starts it in the background first (--no-launch to fail instead).",
        "To set up many things at once, write a setup file and run diffy apply; diffy export prints the current setup in the same format.",
    ]

    static let globalOptions = [
        CommandHelp.Option(flag: "--json", description: "Print the result as JSON."),
        CommandHelp.Option(flag: "--no-launch", description: "Don't start Diffy if it isn't running."),
    ]

    static let commands: [CommandHelp] = [
        CommandHelp("status", usage: "diffy status [REPO] [--group GROUP] [--all] [--files] [--refresh]",
                    summary: "Live diff counts: per group, then per repository with branch, counts, errors and whether Diffy is still reading it (pending). Inside a tracked repository it shows that repository's group; elsewhere, every group.",
                    options: [("--group GROUP", "Only this group."), ("--all", "Every group, wherever you are."), ("--files", "List changed files with status words and counts."), ("--refresh", "Re-read the repositories first instead of using Diffy's live state.")],
                    examples: ["diffy status", "diffy status --all --json", "diffy status app --files"]),
        CommandHelp("groups", usage: "diffy groups",
                    summary: "List groups in menu-bar order with their color, label, visibility and repository counts."),
        CommandHelp("repos", usage: "diffy repos [--group GROUP]",
                    summary: "List tracked repositories and discovered worktrees with their group, path, editor, recent-commit limit, whether they count in totals, and hidden worktrees.",
                    options: [("--group GROUP", "Only this group.")]),
        CommandHelp("history", usage: "diffy history [REPO] [--limit N] [--sha SHA]",
                    summary: "Recent commits (at most 20) with whether each is pushed to the upstream. With --sha, also that commit's changed files.",
                    options: [("--limit N", "How many commits, 1–20 (default: the repository's setting)."), ("--sha SHA", "Show the files of this commit (must be among the listed ones).")],
                    examples: ["diffy history", "diffy history app --limit 20 --json"]),

        CommandHelp("group create", usage: "diffy group create NAME [--color C] [--label L] [--label-position leading|trailing] [--additions-color C] [--removals-color C] [--hidden]",
                    summary: "Make a new, empty group (a new badge in the menu bar).",
                    options: groupOptions,
                    examples: ["diffy group create Work --color purple --label W"]),
        CommandHelp("group set", usage: "diffy group set [GROUP] [--name NAME] [--color C] [--label L] [--label-position P] [--additions-color C] [--removals-color C] [--hidden | --visible]",
                    summary: "Change a group: rename it, recolor it, label it, or hide its badge from the menu bar.",
                    options: [("--name NAME", "Rename the group.")] + groupOptions + [("--visible", "Show the group's badge in the menu bar again.")],
                    examples: ["diffy group set --color teal", "diffy group set Work --label 🔥 --label-position trailing", "diffy group set Side --hidden"]),
        CommandHelp("group remove", usage: "diffy group remove GROUP --keep-repos | --remove-repos",
                    summary: "Remove a group. Its repositories either each get a group of their own (--keep-repos) or stop being tracked (--remove-repos). Nothing on disk changes.",
                    options: [("--keep-repos", "Give each repository its own group."), ("--remove-repos", "Stop tracking the group's repositories.")]),
        CommandHelp("group order", usage: "diffy group order GROUP GROUP...",
                    summary: "Put groups in this order in the menu bar; groups not listed follow.",
                    examples: ["diffy group order Work Side Notes"]),

        CommandHelp("repo add", usage: "diffy repo add [[NAME:]PATH] [--group GROUP | --new-group NAME] [--name NAME]",
                    summary: "Track a repository (default: the one you're in) in a new group named after its folder, an existing group, or a new group you name. Worktrees under it are found automatically. Adding the path of a discovered worktree tracks it separately.",
                    options: [("--group GROUP", "Add to this existing group."), ("--new-group NAME", "Add to a new group with this name."), ("--name NAME", "Show it under this name instead of the folder name.")],
                    examples: ["diffy repo add", "diffy repo add ~/code/api --group Work", "diffy repo add build-box:~/code/api --group Work", "diffy repo add . --new-group Clients --name Portal"]),
        CommandHelp("repo set", usage: "diffy repo set [REPO] [--name NAME] [--count-in-totals yes|no] [--editor EDITOR] [--commit-limit N] [--separate yes|no]",
                    summary: "Change a repository: its name, whether it counts toward its group's badge, the editor files open in, how many recent commits History shows, and whether it is an entry of its own.",
                    options: [("--name NAME", "Display name (not for discovered worktrees: they're named after their branch)."), ("--count-in-totals yes|no", "no keeps it out of the badge totals and the popover."), ("--editor EDITOR", "default, app:<bundle id>, or command:<shell command> with {path}, {repo} and, on another machine, {host}."), ("--commit-limit N", "1–20 recent commits."), ("--separate yes|no", "yes shows it apart from the project's other checkouts.")],
                    examples: ["diffy repo set --count-in-totals no", "diffy repo set api --editor app:com.microsoft.VSCode"]),
        CommandHelp("repo move", usage: "diffy repo move [REPO] --group GROUP | --new-group NAME",
                    summary: "Move a repository, with its worktrees, to another group or a new one.",
                    options: [("--group GROUP", "Move into this group."), ("--new-group NAME", "Move into a new group with this name.")]),
        CommandHelp("repo remove", usage: "diffy repo remove [REPO]",
                    summary: "Stop tracking a repository and its worktrees. Nothing on disk changes; an emptied group stays until you remove it."),
        CommandHelp("repo order", usage: "diffy repo order REPO REPO...",
                    summary: "Order repositories within their group (or worktrees under their repository). Unlisted ones keep their places.",
                    examples: ["diffy repo order api app web"]),

        CommandHelp("worktree track", usage: "diffy worktree track [REPO] [--group GROUP | --new-group NAME]",
                    summary: "Give a discovered worktree a row of its own, in a group (default: a new group named after its branch).",
                    options: [("--group GROUP", "Track it in this group."), ("--new-group NAME", "Track it in a new group with this name.")]),
        CommandHelp("worktree stop", usage: "diffy worktree stop [REPO]",
                    summary: "Hide a discovered worktree without touching it on disk. It stays hidden until a different branch is checked out there or you restore it."),
        CommandHelp("worktree restore", usage: "diffy worktree restore [NAME:]PATH",
                    summary: "Show a hidden worktree again. diffy repos lists hidden worktrees."),

        CommandHelp("machines", usage: "diffy machines",
                    summary: "List other machines: address, whether each answers, when an offline one was last seen, and how many repositories Diffy shows from it."),
        CommandHelp("machine add", usage: "diffy machine add ADDRESS [--name NAME]",
                    summary: "Connect to another machine over SSH and list the repositories found on it, ready for diffy repo add. ADDRESS is what you'd type after ssh. Nothing is saved if it can't connect.",
                    options: [("--name NAME", "What to call it (default: the host's first label).")],
                    examples: ["diffy machine add me@build-box", "diffy repo add build-box:~/code/api --group Work"]),
        CommandHelp("machine repos", usage: "diffy machine repos NAME",
                    summary: "Look for repositories on a machine again, up to four folders below its home folder. Others can be added by path."),
        CommandHelp("machine set", usage: "diffy machine set NAME [--name NAME] [--address ADDRESS]",
                    summary: "Rename a machine or change its address. Its repositories stay.",
                    options: [("--name NAME", "The new name."), ("--address ADDRESS", "The new address.")]),
        CommandHelp("machine remove", usage: "diffy machine remove NAME [--remove-repos]",
                    summary: "Forget a machine. Nothing on it changes.",
                    options: [("--remove-repos", "Also stop tracking its repositories; needed when it has any.")]),

        CommandHelp("settings", usage: "diffy settings [--interface modern|classic] [--appearance standard|glass] [--launch-at-login yes|no]",
                    summary: "Show or change app settings. With no options it shows them, with the app version and settings file.",
                    options: [("--interface modern|classic", "The popover and window design."), ("--appearance standard|glass", "Apple Glass (Classic interface only)."), ("--launch-at-login yes|no", "Start Diffy at login (works when Diffy is in /Applications).")]),
        CommandHelp("export", usage: "diffy export [--output FILE]",
                    summary: "Print the whole setup as a setup file: groups in menu-bar order with their colors and labels, and each group's repositories with their settings.",
                    options: [("--output FILE", "Write it to FILE instead.")]),
        CommandHelp("apply", usage: "diffy apply FILE|- [--dry-run] [--prune]",
                    summary: """
                    Make Diffy match a setup file (JSON, same shape as diffy export) in one step. Groups and machines match by name, repositories by path; a field left out keeps its value. \
                    Listed repositories are added or moved to their listed group; listed groups and repositories take the file's order. \
                    Nothing is removed unless --prune is given. Example file: {"groups": [{"name": "Work", "color": "purple", "label": "W", \
                    "repositories": [{"path": "~/code/app"}, {"path": "~/code/api", "countInTotals": false}, {"machine": "build-box", "path": "~/code/api"}]}], \
                    "machines": [{"name": "build-box", "address": "me@build-box"}]}
                    """,
                    options: [("--dry-run", "Print what would change, change nothing."), ("--prune", "Also stop tracking groups and repositories the file doesn't list.")],
                    examples: ["diffy apply setup.json --dry-run", "diffy export > setup.json", "cat setup.json | diffy apply -"]),
        CommandHelp("help", usage: "diffy help [COMMAND] [--json]",
                    summary: "This help. With --json, every command and option as JSON."),
        CommandHelp("version", usage: "diffy version", summary: "The CLI's version and protocol."),
    ]

    private static var groupOptions: [(String, String)] {
        [
            ("--color C", "Badge pill color, or none."),
            ("--label L", "One or two characters or one emoji, or none."),
            ("--label-position P", "leading or trailing."),
            ("--additions-color C", "Color of the + count, or system."),
            ("--removals-color C", "Color of the - count, or system."),
            ("--hidden", "Remove the group's badge from the menu bar (it keeps counting)."),
        ]
    }

    static var document: HelpDocument {
        HelpDocument(tool: "diffy", about: about, notes: notes, globalOptions: globalOptions, commands: commands)
    }

    /// Commands whose name starts with `topic` (`group` matches every group command).
    static func matching(_ topic: String) -> [CommandHelp] {
        let normalized = topic.trimmingCharacters(in: .whitespaces).lowercased()
        let exact = commands.filter { $0.command == normalized }
        if !exact.isEmpty { return exact }
        let family = commands.filter { $0.command.hasPrefix(normalized + " ") }
        if !family.isEmpty { return family }
        return commands.filter { $0.command.hasPrefix(normalized) }
    }

    static func text(topic: String?) -> String {
        guard let topic, !topic.isEmpty else { return overview }
        let matches = matching(topic)
        guard !matches.isEmpty else { return "No command \"\(topic)\".\n\n" + overview }
        return matches.map(detail).joined(separator: "\n\n")
    }

    static func usage(for topic: String) -> String? {
        let matches = matching(topic)
        guard !matches.isEmpty else { return nil }
        return matches.map { "usage: \($0.usage)" }.joined(separator: "\n")
    }

    private static var overview: String {
        var lines = [about, "", "Commands:"]
        let width = commands.map(\.command.count).max() ?? 0
        for command in commands {
            let summary = command.summary.split(separator: ".").first.map(String.init) ?? command.summary
            lines.append("  " + command.command.padding(toLength: width + 2, withPad: " ", startingAt: 0) + summary + ".")
        }
        lines += ["", "Notes:"] + notes.map { "  • " + $0 }
        lines += ["", "Global options: --json, --no-launch. `diffy help COMMAND` for details."]
        return lines.joined(separator: "\n")
    }

    private static func detail(_ command: CommandHelp) -> String {
        var lines = ["usage: \(command.usage)", "", command.summary]
        if !command.options.isEmpty {
            lines.append("")
            let width = command.options.map(\.flag.count).max() ?? 0
            lines += command.options.map { "  " + $0.flag.padding(toLength: width + 2, withPad: " ", startingAt: 0) + $0.description }
        }
        if !command.examples.isEmpty {
            lines += ["", "Examples:"] + command.examples.map { "  " + $0 }
        }
        return lines.joined(separator: "\n")
    }
}
