import DiffyCore
import Foundation
import XCTest
@testable import DiffyCLI

final class CommandLineParserTests: XCTestCase {
    private let inRepo = CommandLineParser(cwd: "/Users/me/code/app/Sources", currentRepository: "/Users/me/code/app", workingTreeRoot: { _ in nil })
    private let outside = CommandLineParser(cwd: "/Users/me", currentRepository: nil, workingTreeRoot: { _ in nil })

    private func request(_ arguments: [String], parser: CommandLineParser? = nil) throws -> ControlCommand {
        let parsed = try (parser ?? inRepo).parse(arguments)
        guard case .request(let command) = parsed.invocation else {
            XCTFail("expected a request for \(arguments)")
            throw UsageError(message: "not a request")
        }
        return command
    }

    func testMachinesAndPathsOnThem() throws {
        XCTAssertEqual(try request(["machine", "add", "me@build-box", "--name", "box"]), .addMachine(address: "me@build-box", name: "box"))
        XCTAssertEqual(try request(["machine", "repos", "box"]), .scanMachine("box"))
        XCTAssertEqual(try request(["machine", "set", "box", "--address", "me@192.0.2.7"]), .updateMachine("box", name: nil, address: "me@192.0.2.7"))
        XCTAssertEqual(try request(["machine", "remove", "box", "--remove-repos"]), .removeMachine("box", removeRepositories: true))
        XCTAssertEqual(try request(["machines"]), .listMachines)
        XCTAssertNotNil(usageError(["machine", "add"]))
        XCTAssertNotNil(usageError(["machine", "remove"]))

        XCTAssertEqual(
            try request(["repo", "add", "box:~/code/api", "--group", "Work"], parser: outside),
            .addRepository(path: "~/code/api", machine: "box", destination: .group(.name("Work")), name: nil)
        )
        XCTAssertEqual(try request(["repo", "remove", "box:/srv/api"]), .removeRepository(.remote(machine: "box", path: "/srv/api")))
        XCTAssertEqual(try request(["worktree", "restore", "box:/srv/fix"]), .restoreWorktree(path: "/srv/fix", machine: "box"))
        XCTAssertEqual(try request(["repo", "remove", "/srv/a:/b"]), .removeRepository(.path("/srv/a:/b")), "a colon inside a path is just a path")
    }

    private func usageError(_ arguments: [String], parser: CommandLineParser? = nil) -> UsageError? {
        do {
            _ = try (parser ?? inRepo).parse(arguments)
            return nil
        } catch {
            return error as? UsageError
        }
    }

    func testStatusPassesTheCurrentRepositoryAndFilters() throws {
        XCTAssertEqual(try request(["status"]), .status(StatusQuery(currentRepositoryPath: "/Users/me/code/app")))
        XCTAssertEqual(try request(["status", "--all", "--files", "--refresh"], parser: outside), .status(StatusQuery(all: true, includeFiles: true, refresh: true)))
        XCTAssertEqual(try request(["status", "--group", "Work"]), .status(StatusQuery(group: .name("Work"), currentRepositoryPath: "/Users/me/code/app")))
        XCTAssertEqual(try request(["st", "api"]), .status(StatusQuery(repository: .name("api"), currentRepositoryPath: "/Users/me/code/app")))
    }

    func testGlobalFlagsWorkAnywhere() throws {
        let parsed = try inRepo.parse(["groups", "--json", "--no-launch"])
        XCTAssertEqual(parsed.invocation, .request(.listGroups))
        XCTAssertTrue(parsed.json)
        XCTAssertTrue(parsed.noLaunch)
        XCTAssertTrue(try inRepo.parse(["--json", "groups"]).json)
    }

    func testRepositoryArgumentsArePathsOrNames() {
        XCTAssertEqual(inRepo.repositoryRef("."), .path("/Users/me/code/app/Sources"))
        XCTAssertEqual(inRepo.repositoryRef(".."), .path("/Users/me/code/app"))
        XCTAssertEqual(inRepo.repositoryRef("../../api"), .path("/Users/me/code/api"))
        XCTAssertEqual(inRepo.repositoryRef("/opt/x/"), .path("/opt/x"))
        XCTAssertEqual(inRepo.repositoryRef("~/notes"), .path(NSString(string: "~/notes").expandingTildeInPath))
        XCTAssertEqual(inRepo.repositoryRef("api"), .name("api"))
    }

    func testPathArgumentsMoveUpToTheirWorkingTreeRoot() throws {
        let parser = CommandLineParser(cwd: "/Users/me/code/app/Sources", currentRepository: "/Users/me/code/app") { path in
            path.hasPrefix("/Users/me/code/app") ? "/Users/me/code/app" : nil
        }
        XCTAssertEqual(parser.repositoryRef("."), .path("/Users/me/code/app"))
        XCTAssertEqual(parser.repositoryRef("../../api"), .path("/Users/me/code/api"), "not in a working tree: kept as given")
        XCTAssertEqual(try request(["repo", "add", "."], parser: parser), .addRepository(path: "/Users/me/code/app", destination: .newGroup(name: nil), name: nil))
        XCTAssertEqual(try request(["worktree", "restore", "./gone"], parser: parser), .restoreWorktree(path: "/Users/me/code/app/Sources/gone"), "restore takes the path as given")
    }

    func testGroupCommands() throws {
        XCTAssertEqual(
            try request(["group", "create", "Side Projects", "--color", "purple", "--label=🔥", "--hidden"]),
            .createGroup(name: "Side Projects", changes: GroupChanges(color: "purple", label: "🔥", hidden: true))
        )
        XCTAssertEqual(
            try request(["group", "set", "--color", "teal", "--visible"]),
            .updateGroup(.repository(.path("/Users/me/code/app")), changes: GroupChanges(color: "teal", hidden: false))
        )
        XCTAssertEqual(
            try request(["group", "set", "Work", "--name", "Clients", "--label-position", "trailing", "--additions-color", "system"]),
            .updateGroup(.name("Work"), changes: GroupChanges(name: "Clients", additionColor: "system", labelPosition: "trailing"))
        )
        XCTAssertEqual(try request(["group", "remove", "Work", "--keep-repos"]), .removeGroup(.name("Work"), choice: .keepRepositories))
        XCTAssertEqual(try request(["group", "rm", "--remove-repos", "Work"]), .removeGroup(.name("Work"), choice: .removeRepositories))
        XCTAssertEqual(try request(["group", "order", "B", "A"]), .orderGroups([.name("B"), .name("A")]))

        XCTAssertNotNil(usageError(["group", "remove", "Work"]))
        XCTAssertNotNil(usageError(["group", "set", "--hidden", "--visible"]))
        XCTAssertNotNil(usageError(["group", "set", "--color", "red"], parser: outside))
        XCTAssertNotNil(usageError(["group", "order", "A"]))
        XCTAssertEqual(usageError(["group", "create"])?.topic, "group create")
    }

    func testRepositoryCommands() throws {
        XCTAssertEqual(try request(["repo", "add"]), .addRepository(path: "/Users/me/code/app", destination: .newGroup(name: nil), name: nil))
        XCTAssertEqual(
            try request(["repo", "add", "../../api", "--group", "Work", "--name", "API"]),
            .addRepository(path: "/Users/me/code/api", destination: .group(.name("Work")), name: "API")
        )
        XCTAssertEqual(
            try request(["repo", "add", "--new-group", "Clients", "/srv/portal"]),
            .addRepository(path: "/srv/portal", destination: .newGroup(name: "Clients"), name: nil)
        )
        XCTAssertEqual(
            try request(["repo", "set", "--count-in-totals", "no", "--editor", "command:code {path}", "--commit-limit", "12", "--separate", "yes"]),
            .updateRepository(.path("/Users/me/code/app"), changes: RepositoryChanges(countInTotals: false, editor: "command:code {path}", recentCommitLimit: 12, separate: true))
        )
        XCTAssertEqual(try request(["repo", "move", "api", "--new-group", "APIs"]), .moveRepository(.name("api"), destination: .newGroup(name: "APIs")))
        XCTAssertEqual(try request(["repo", "remove"]), .removeRepository(.path("/Users/me/code/app")))
        XCTAssertEqual(try request(["repo", "order", "web", "./x", "api"]), .orderRepositories([.name("web"), .path("/Users/me/code/app/Sources/x"), .name("api")]))

        XCTAssertNotNil(usageError(["repo", "add"], parser: outside))
        XCTAssertNotNil(usageError(["repo", "move", "api"]))
        XCTAssertNotNil(usageError(["repo", "move", "--group", "A", "--new-group", "B"]))
        XCTAssertNotNil(usageError(["repo", "set", "--count-in-totals", "maybe"]))
        XCTAssertNotNil(usageError(["repo", "set", "--commit-limit", "lots"]))
        XCTAssertNotNil(usageError(["repo", "add", "--new-group"]))
    }

    func testWorktreeHistorySettingsExportApply() throws {
        XCTAssertEqual(try request(["worktree", "track"]), .trackWorktree(.path("/Users/me/code/app"), destination: .newGroup(name: nil)))
        XCTAssertEqual(try request(["wt", "track", "fix", "--group", "Work"]), .trackWorktree(.name("fix"), destination: .group(.name("Work"))))
        XCTAssertEqual(try request(["worktree", "stop", "fix"]), .stopTrackingWorktree(.name("fix")))
        XCTAssertEqual(try request(["worktree", "restore", "../fix"]), .restoreWorktree(path: "/Users/me/code/app/fix"))
        XCTAssertEqual(try request(["history", "--limit", "20", "--sha", "abc123"]), .history(repository: .path("/Users/me/code/app"), limit: 20, sha: "abc123"))
        XCTAssertEqual(try request(["settings"]), .getSettings)
        XCTAssertEqual(try request(["settings", "--interface", "classic", "--launch-at-login", "yes"]), .updateSettings(SettingsChanges(interface: "classic", launchAtLogin: true)))

        XCTAssertEqual(try inRepo.parse(["export", "-o", "setup.json"]).invocation, .export(output: "/Users/me/code/app/Sources/setup.json"))
        XCTAssertEqual(try inRepo.parse(["apply", "-", "--dry-run"]).invocation, .apply(source: "-", dryRun: true, prune: false))
        XCTAssertEqual(try inRepo.parse(["apply", "--prune", "~/setup.json"]).invocation, .apply(source: NSString(string: "~/setup.json").expandingTildeInPath, dryRun: false, prune: true))
        XCTAssertNotNil(usageError(["apply"]))
    }

    func testHelpVersionAndUnknowns() throws {
        XCTAssertEqual(try inRepo.parse([]).invocation, .help(topic: nil))
        XCTAssertEqual(try inRepo.parse(["help", "repo", "add"]).invocation, .help(topic: "repo add"))
        XCTAssertEqual(try inRepo.parse(["status", "--help"]).invocation, .help(topic: "status"))
        XCTAssertEqual(try inRepo.parse(["--version"]).invocation, .version)
        XCTAssertNotNil(usageError(["frobnicate"]))
        XCTAssertEqual(usageError(["status", "--bogus"])?.message, "Unknown option --bogus.")
        XCTAssertEqual(usageError(["groups", "extra"])?.message, "Unexpected argument \"extra\".")
        XCTAssertEqual(try request(["repo", "remove", "--", "-weird-name"]), .removeRepository(.name("-weird-name")))
    }

    func testHelpTopicsMatchCommandFamilies() {
        XCTAssertEqual(HelpCatalog.matching("repo").map(\.command), ["repo add", "repo set", "repo move", "repo remove", "repo order"])
        XCTAssertEqual(HelpCatalog.matching("repos").map(\.command), ["repos"])
        XCTAssertEqual(HelpCatalog.matching("group set").map(\.command), ["group set"])
        XCTAssertTrue(HelpCatalog.matching("nope").isEmpty)
    }
}
