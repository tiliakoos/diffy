import Foundation
import XCTest
@testable import Diffy
@testable import DiffyCore

/// Machines end to end through the control service, with the real helper running on this Mac in
/// place of ssh. A file named `down` in the test folder makes the "machine" unreachable.
@MainActor
final class MachineTests: XCTestCase {
    private var directory: URL!
    private var store: DiffyStore!
    private var service: ControlService!

    override func setUp() async throws {
        directory = URL(fileURLWithPath: canonicalPath(try TestGit.temporaryDirectory(self).path))
        store = DiffyStore(storageURL: directory.appendingPathComponent("repositories.json"))
        let root = directory.path
        store.machineCommand = ("/bin/sh", ["-c", """
        if [ -e '\(root)/down' ]; then echo 'ssh: connect to host build-box port 22: Operation timed out' >&2; exit 255; fi
        export HOME='\(root)'; \(RemoteConnection.helperCommand)
        """])
        let suite = "DiffyMachineTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        service = ControlService(store: store, defaults: UserDefaults(suiteName: suite)!)
    }

    override func tearDown() async throws {
        store.stop()
    }

    private func setReachable(_ reachable: Bool) throws {
        let flag = directory.appendingPathComponent("down")
        if reachable { try FileManager.default.removeItem(at: flag) } else { try Data().write(to: flag) }
    }

    private func row(_ name: String) async throws -> RepositoryStatus {
        guard case .status(let report) = try await service.execute(.status(StatusQuery(all: true))) else {
            throw ControlError(.failed, "wrong result")
        }
        return try XCTUnwrap(report.groups.flatMap(\.repositories).first { $0.name == name })
    }

    private func expectError(_ command: ControlCommand, containing text: String, line: UInt = #line) async {
        do {
            _ = try await service.execute(command)
            XCTFail("expected an error", line: line)
        } catch {
            let message = (error as? ControlError)?.message ?? "\(error)"
            XCTAssertTrue(message.contains(text), message, line: line)
        }
    }

    private func wait(_ what: String, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func testCheckoutsHereAndOnAMachineAreOneProjectUntilKeptSeparate() async throws {
        func checkout(_ path: String, origin: String) throws -> String {
            let url = try TestGit.makeRepository(at: directory.appendingPathComponent(path))
            try TestGit.run(["remote", "add", "origin", origin], in: url)
            return url.path
        }
        let here = try checkout("mac/app", origin: "git@github.com:me/app.git")
        let there = try checkout("code/app", origin: "https://token@github.com/me/app")
        try TestGit.run(["worktree", "add", "-q", "-b", "fix", directory.path + "/code/fix"], in: URL(fileURLWithPath: there))
        try "one\ntwo\n".write(toFile: here + "/tracked.txt", atomically: true, encoding: .utf8)

        let group = store.addGroup(name: "Work")
        let other = try TestGit.makeRepository(at: directory.appendingPathComponent("mac/other"))
        store.addRepository(path: here, destination: .existingGroup(group.id))
        store.addRepository(path: other.path, destination: .existingGroup(group.id))
        let machine = try await store.addMachine(address: "me@build-box", name: nil)
        store.addRepository(path: there, on: machine.id, destination: .existingGroup(group.id))

        let projects = { self.store.projects(in: group.id, includeHidden: false) }
        await wait("one project") { projects().map(\.name) == ["app", "other"] && projects()[0].checkouts.count == 3 }
        let settings = try String(contentsOf: directory.appendingPathComponent("repositories.json"), encoding: .utf8)
        XCTAssertFalse(settings.contains("token"), "credentials in a remote's URL are never stored")

        guard case .status(let report) = try await service.execute(.status(StatusQuery(repository: .name("app")))) else { return XCTFail() }
        XCTAssertEqual(report.groups.flatMap(\.repositories).map(\.name), ["app", "app", "fix"], "a project's name covers every checkout")
        XCTAssertEqual(Set(report.groups.flatMap(\.repositories).map(\.projectID)).count, 1)

        store.moveProject(projects()[0].id, in: group.id, by: 1, includeHidden: false)
        XCTAssertEqual(store.orderedRepositories(in: group.id, includeHidden: false).map(\.displayName), ["other", "app", "app", "fix"], "a project moves with all its checkouts")

        // Away, or after a restart, it stays together: the origin is remembered.
        try setReachable(false)
        let restarted = DiffyStore(storageURL: directory.appendingPathComponent("repositories.json"))
        restarted.load()
        XCTAssertEqual(restarted.projects(in: group.id, includeHidden: false).map(\.name), ["other", "app"])

        _ = try await service.execute(.updateRepository(.remote(machine: "build-box", path: there), changes: RepositoryChanges(separate: true)))
        XCTAssertEqual(projects().map(\.checkouts.count), [1, 1, 2])
        await expectError(.updateRepository(.name("fix"), changes: RepositoryChanges(separate: true)), containing: "worktree track")
    }

    func testAddScanTrackLoseAndRemoveAMachine() async throws {
        let repo = try TestGit.makeRepository(at: directory.appendingPathComponent("code/app"))
        try TestGit.run(["worktree", "add", "-q", "-b", "fix", directory.appendingPathComponent("code/app-fix").path], in: repo)
        try "one\ntwo\n".write(to: repo.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try "a\nb\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        try setReachable(false)
        await expectError(.addMachine(address: "me@build-box", name: nil), containing: "timed out")
        XCTAssertTrue(store.machines.isEmpty, "a machine that can't be reached isn't kept")
        try setReachable(true)

        guard case .machine(let added) = try await service.execute(.addMachine(address: "me@build-box", name: nil)) else { return XCTFail() }
        XCTAssertEqual(added.machine.name, "build-box")
        XCTAssertEqual(added.found.map(\.reference), ["build-box:\(repo.path)"])
        await expectError(.addMachine(address: "me@other", name: "Build-Box"), containing: "already exists")

        await expectError(.addRepository(path: "~/code", machine: "build-box", destination: .newGroup(name: nil), name: nil), containing: "isn't a git working tree")
        _ = try await service.execute(.addRepository(path: "~/code/app", machine: "build-box", destination: .newGroup(name: "Work"), name: nil))
        // The same folder as a repository of this Mac is a separate row.
        _ = try await service.execute(.addRepository(path: repo.path, destination: .group(.name("Work")), name: "here"))

        let app = try await row("app")
        XCTAssertEqual([app.machine, String(app.added), app.branch], ["build-box", "3", "main"])
        XCTAssertEqual(app.offline, false)
        XCTAssertEqual(store.repositories.filter { $0.machineID != nil }.map(\.displayName).sorted(), ["app", "fix"], "worktrees there are found too")
        guard case .history(let history) = try await service.execute(.history(repository: .remote(machine: "build-box", path: "~/code/app"), limit: nil, sha: nil)) else { return XCTFail() }
        XCTAssertEqual(history.commits.map(\.subject), ["initial"])

        let fix = try XCTUnwrap(store.repositories.first { $0.displayName == "fix" && $0.machineID != nil })
        store.removeWorktree(repositoryID: fix.id)
        XCTAssertNotNil(store.lastWorktreeRemovalError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fix.path))

        // Losing it keeps the last counts.
        try setReachable(false)
        let id = store.machines[0].id
        store.links[id]?.connect()
        await wait("offline") { store.machineStates[id]?.status == .offline }
        let lost = try await row("app")
        XCTAssertEqual(lost.offline, true)
        XCTAssertEqual(lost.added, 3)
        XCTAssertNil(lost.error)

        try setReachable(true)
        try "one\n".write(to: repo.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        store.links[id]?.connect(announcing: true)
        let appID = app.id
        await wait("fresh counts") { store.summaries[appID]?.addedLines == 2 }

        await expectError(.removeMachine("build-box", removeRepositories: false), containing: "--remove-repos")
        _ = try await service.execute(.removeMachine("build-box", removeRepositories: true))
        XCTAssertEqual(store.repositories.filter { $0.parentRepositoryID == nil }.map(\.displayName), ["here"])
        XCTAssertTrue(store.links.isEmpty)
    }

    func testRestartingWhileTheMachineIsAwayNeverLooksClean() async throws {
        let repo = try TestGit.makeRepository(at: directory.appendingPathComponent("app"))
        _ = try await store.addMachine(address: "me@build-box", name: nil)
        let id = store.machines[0].id
        try store.insertRepository(path: repo.path, on: id, destination: .newGroup, validated: true)
        store.stop()

        try setReachable(false)
        let restarted = DiffyStore(storageURL: directory.appendingPathComponent("repositories.json"))
        restarted.machineCommand = store.machineCommand
        restarted.load()
        restarted.start()
        defer { restarted.stop() }
        await wait("offline") { restarted.machineStates[id]?.status == .offline }
        XCTAssertEqual(restarted.machines.map(\.home), [directory.path])
        XCTAssertNil(restarted.summaries[restarted.repositories[0].id])
        let status = RepositoryStatus(repository: restarted.repositories[0], summary: nil, parentName: nil, pending: false, includeFiles: false)
        XCTAssertFalse(status.clean)
    }

    func testApplyAddsAMachineAndItsRepositoriesInOneStep() async throws {
        let repo = try TestGit.makeRepository(at: directory.appendingPathComponent("app"))
        var document = SetupDocument(
            groups: [SetupGroup(name: "Work", repositories: [SetupRepository(path: "~/app", machine: "build-box")])],
            machines: [SetupMachine(name: "build-box", address: "me@build-box")]
        )
        guard case .plan(let dry) = try await service.execute(.applySetup(document, dryRun: true, prune: false)) else { return XCTFail() }
        XCTAssertFalse(dry.changes.isEmpty)
        XCTAssertTrue(store.machines.isEmpty && store.repositories.isEmpty && store.links.isEmpty)

        _ = try await service.execute(.applySetup(document, dryRun: false, prune: false))
        XCTAssertEqual(store.repositories.map(\.path), [repo.path])
        XCTAssertEqual(store.machines.map(\.home), [directory.path])
        XCTAssertEqual(store.links.count, 1)
        let app = try await row("app")
        XCTAssertTrue(app.clean)

        guard case .plan(let again) = try await service.execute(.applySetup(document, dryRun: false, prune: true)) else { return XCTFail() }
        XCTAssertEqual(again.changes, [])
        document.groups[0].repositories?[0].path = "~/missing"
        await expectError(.applySetup(document, dryRun: false, prune: false), containing: "nothing was applied")
    }

    func testRemoteFilesOpenThroughTheEditorsOwnLink() {
        let machine = Machine(name: "build-box", address: "me@build-box")
        XCTAssertEqual(
            EditorLauncher.remoteURL("/home/me/a b.txt", on: machine, bundleIdentifier: "com.microsoft.VSCode")?.absoluteString,
            "vscode://vscode-remote/ssh-remote+me@build-box/home/me/a%20b.txt"
        )
        XCTAssertNil(EditorLauncher.remoteURL("/a", on: machine, bundleIdentifier: "com.apple.dt.Xcode"))
        let url = URL(fileURLWithPath: "/a b")
        XCTAssertEqual(EditorLauncher.expandedCommand("e {host} {path}", fileURL: url, repositoryURL: url, host: "me@x;y"), "e 'me@x;y' '/a b'")
        XCTAssertNil(EditorLauncher.expandedCommand("e \"{host}\"", fileURL: url, repositoryURL: url, host: "x"))
    }

    func testTooltipSplitsCountsByMachine() {
        let box = Machine(name: "build-box", address: "x")
        let here = RepositoryConfig(displayName: "a", path: "/a", groupID: UUID())
        let there = RepositoryConfig(displayName: "b", path: "/b", machineID: box.id, groupID: UUID())
        XCTAssertNil(MachineBreakdown.text(repositories: [here], counts: [nil: (1, 2)], machines: [box], states: [:]))
        XCTAssertEqual(
            MachineBreakdown.text(repositories: [here, there], counts: [nil: (1, 2), box.id: (30, 4)], machines: [box], states: [box.id: MachineState(status: .offline)]),
            "This Mac: +1 \u{2212}2\nbuild-box: +30 \u{2212}4 (offline)"
        )
    }
}
