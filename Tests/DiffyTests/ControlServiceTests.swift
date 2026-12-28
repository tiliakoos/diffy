import Foundation
import XCTest
import DiffyCore
@testable import Diffy

@MainActor
final class ControlServiceTests: XCTestCase {
    private var directory: URL!
    private var store: DiffyStore!
    private var service: ControlService!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        directory = try TestGit.temporaryDirectory(self)
        store = DiffyStore(storageURL: directory.appendingPathComponent("repositories.json"))
        let suite = "DiffyControlTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        service = ControlService(store: store, defaults: defaults)
    }

    override func tearDown() async throws {
        store.stop()
    }

    private func change(_ command: ControlCommand) async throws -> ChangeReport {
        guard case .change(let report) = try await service.execute(command) else {
            XCTFail("expected a change report")
            throw ControlError(.failed, "wrong result")
        }
        return report
    }

    private func status(_ query: StatusQuery = StatusQuery(all: true)) async throws -> StatusReport {
        guard case .status(let report) = try await service.execute(.status(query)) else {
            throw ControlError(.failed, "wrong result")
        }
        return report
    }

    private func expectError(_ code: ControlError.Code, _ command: ControlCommand, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await service.execute(command)
            XCTFail("expected \(code)", file: file, line: line)
        } catch let error as ControlError {
            XCTAssertEqual(error.code, code, error.message, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    func testCreateAndUpdateGroupValidatesEverythingFirst() async throws {
        let created = try await change(.createGroup(name: "Work", changes: GroupChanges(color: "purple", label: "🔥")))
        XCTAssertEqual(created.groups.first?.color, "#AF52DE")
        XCTAssertEqual(created.groups.first?.label, "🔥")
        await expectError(.invalid, .createGroup(name: "work", changes: GroupChanges()))

        await expectError(.invalid, .updateGroup(.name("Work"), changes: GroupChanges(color: "blue", label: "TOO LONG")))
        XCTAssertEqual(store.groups[0].diffColors.badgeBackgroundHex, "#AF52DE", "a bad label leaves the color alone too")

        let updated = try await change(.updateGroup(.name("WORK"), changes: GroupChanges(name: "Clients", labelPosition: "trailing", hidden: true)))
        XCTAssertEqual(updated.groups.first?.name, "Clients")
        XCTAssertEqual(store.groups[0].badgeLabel, BadgeLabel(text: "🔥", position: .trailing))
        XCTAssertTrue(store.groups[0].isHidden)
        await expectError(.invalid, .updateGroup(.name("Clients"), changes: GroupChanges()))
        await expectError(.notFound, .updateGroup(.name("Nope"), changes: GroupChanges(hidden: false)))
    }

    func testAddRepositoryReportsDiscoveredWorktreesAndStatusIsNotPending() async throws {
        let repo = try TestGit.makeRepository(at: directory.appendingPathComponent("app"))
        let worktree = directory.appendingPathComponent("app-feature")
        try TestGit.run(["worktree", "add", "-q", "-b", "feature", worktree.path], in: repo)
        try "two\n".write(to: repo.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)

        let added = try await change(.addRepository(path: repo.path, destination: .newGroup(name: "Work"), name: nil))
        XCTAssertEqual(added.groups.map(\.name), ["Work"])
        XCTAssertTrue(added.message.contains("Found 1 worktree under it: feature"), added.message)

        let report = try await status(StatusQuery(currentRepositoryPath: worktree.path, includeFiles: true))
        XCTAssertEqual(report.groups.count, 1)
        let rows = report.groups[0].repositories
        XCTAssertEqual(rows.map(\.name), ["app", "feature"])
        XCTAssertEqual(rows[0].branch, "main")
        XCTAssertFalse(rows[0].pending)
        XCTAssertEqual(rows[0].added, 1)
        XCTAssertEqual(rows[0].files?.first?.status, "modified")
        XCTAssertEqual(rows[1].kind, .worktree)
        XCTAssertTrue(rows[1].clean)
        XCTAssertEqual(report.groups[0].added, 1)

        await expectError(.invalid, .addRepository(path: repo.path, destination: .newGroup(name: nil), name: nil))
        await expectError(.invalid, .addRepository(path: directory.path, destination: .newGroup(name: nil), name: nil))
        await expectError(.invalid, .moveRepository(.name("feature"), destination: .newGroup(name: nil)))
        await expectError(.invalid, .updateRepository(.name("feature"), changes: RepositoryChanges(name: "x")))
        await expectError(.invalid, .removeRepository(.name("feature")))
    }

    func testRepositoryChangesMovesAndWorktreeTracking() async throws {
        let repo = try TestGit.makeRepository(at: directory.appendingPathComponent("app"))
        let worktree = directory.appendingPathComponent("app-fix")
        try TestGit.run(["worktree", "add", "-q", "-b", "fix", worktree.path], in: repo)
        _ = try await change(.addRepository(path: repo.path, destination: .newGroup(name: "Work"), name: "App"))

        let updated = try await change(.updateRepository(.path(repo.path), changes: RepositoryChanges(countInTotals: false, editor: "app:com.example.Editor", recentCommitLimit: 12)))
        XCTAssertEqual(updated.repositories.first?.countInTotals, false)
        XCTAssertEqual(updated.repositories.first?.editor, "app:com.example.Editor")
        XCTAssertEqual(updated.repositories.first?.recentCommitLimit, 12)
        await expectError(.invalid, .updateRepository(.name("App"), changes: RepositoryChanges(recentCommitLimit: 50)))

        let moved = try await change(.moveRepository(.name("app"), destination: .newGroup(name: "Elsewhere")))
        XCTAssertTrue(moved.message.contains("with its 1 worktree"), moved.message)
        XCTAssertEqual(store.repositories.map(\.groupID), Array(repeating: store.groups.first { $0.name == "Elsewhere" }!.id, count: 2))

        let hidden = try await change(.stopTrackingWorktree(.path(worktree.path)))
        XCTAssertTrue(hidden.message.contains("worktree restore"))
        XCTAssertEqual(store.repositories.count, 1)

        _ = try await change(.restoreWorktree(path: worktree.path))
        await store.waitForRefreshes(of: { self.store.repositories.map(\.id) }, timeout: 10)
        try await waitUntil { self.store.repositories.count == 2 }

        let tracked = try await change(.trackWorktree(.path(worktree.path), destination: .group(.name("Work"))))
        XCTAssertEqual(tracked.repositories.first?.kind, .repository)
        XCTAssertEqual(tracked.groups.first?.name, "Work")
        XCTAssertNil(tracked.repositories.first?.separate, "its repository is in another group")
        await expectError(.invalid, .trackWorktree(.path(worktree.path), destination: .group(.name("Work"))))

        let removed = try await change(.removeRepository(.path(worktree.path)))
        XCTAssertTrue(removed.message.contains("Nothing on disk changed"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.path))
    }

    func testHistoryOnlyPassesHexOfAListedCommitToGit() async throws {
        let repo = try TestGit.makeRepository(at: directory.appendingPathComponent("app"))
        _ = try await change(.addRepository(path: repo.path, destination: .newGroup(name: nil), name: nil))

        guard case .history(let history) = try await service.execute(.history(repository: .name("app"), limit: nil, sha: nil)) else {
            return XCTFail("expected history")
        }
        XCTAssertEqual(history.commits.map(\.subject), ["initial"])
        XCTAssertNil(history.commits[0].pushed, "no upstream")

        let sha = String(history.commits[0].sha.prefix(7))
        guard case .history(let detail) = try await service.execute(.history(repository: .name("app"), limit: 3, sha: sha)) else {
            return XCTFail("expected history")
        }
        XCTAssertEqual(detail.files?.map(\.path), ["tracked.txt"])
        XCTAssertEqual(detail.files?.first?.status, "added")

        await expectError(.invalid, .history(repository: .name("app"), limit: nil, sha: "--output=/tmp/x"))
        await expectError(.notFound, .history(repository: .name("app"), limit: nil, sha: "deadbeef"))
        await expectError(.invalid, .history(repository: .name("app"), limit: 0, sha: nil))
    }

    func testOrderingGroupsAndRepositories() async throws {
        let a = try TestGit.makeRepository(at: directory.appendingPathComponent("a"))
        let b = try TestGit.makeRepository(at: directory.appendingPathComponent("b"))
        _ = try await change(.createGroup(name: "One", changes: GroupChanges()))
        _ = try await change(.createGroup(name: "Two", changes: GroupChanges()))
        _ = try await change(.addRepository(path: a.path, destination: .group(.name("One")), name: nil))
        _ = try await change(.addRepository(path: b.path, destination: .group(.name("One")), name: nil))

        _ = try await change(.orderGroups([.name("Two"), .name("One")]))
        XCTAssertEqual(store.groups.map(\.name), ["Two", "One"])

        let ordered = try await change(.orderRepositories([.name("b"), .name("a")]))
        XCTAssertEqual(ordered.message, "Order: b, a.")
        await expectError(.invalid, .orderRepositories([.name("b")]))
    }

    func testRemoveGroupKeepingOrDroppingRepositories() async throws {
        let a = try TestGit.makeRepository(at: directory.appendingPathComponent("a"))
        _ = try await change(.addRepository(path: a.path, destination: .newGroup(name: "Mixed"), name: nil))

        let kept = try await change(.removeGroup(.name("Mixed"), choice: .keepRepositories))
        XCTAssertEqual(kept.groups.map(\.name), ["a"])
        XCTAssertEqual(store.repositories.count, 1)

        let dropped = try await change(.removeGroup(.repository(.name("a")), choice: .removeRepositories))
        XCTAssertTrue(dropped.message.contains("stopped tracking its 1 repository"))
        XCTAssertTrue(store.repositories.isEmpty)
    }

    func testSettingsReadAndWriteTheInterfaceKeys() async throws {
        guard case .settings(let before) = try await service.execute(.getSettings) else { return XCTFail() }
        XCTAssertEqual(before.interface, "modern")
        XCTAssertEqual(before.appearance, "standard")

        guard case .settings(let after) = try await service.execute(.updateSettings(SettingsChanges(interface: "classic", appearance: "glass"))) else { return XCTFail() }
        XCTAssertEqual(after.interface, "classic")
        XCTAssertEqual(after.appearance, "glass")
        XCTAssertEqual(defaults.string(forKey: Interface.key), "classic")
        XCTAssertEqual(defaults.string(forKey: GlassPrefs.modeKey), "appleGlass")
        await expectError(.invalid, .updateSettings(SettingsChanges(interface: "retro")))
        await expectError(.invalid, .updateSettings(SettingsChanges()))
    }

    func testExportApplyRoundTripAndApplyAddsRepositories() async throws {
        let a = try TestGit.makeRepository(at: directory.appendingPathComponent("a"))
        let b = try TestGit.makeRepository(at: directory.appendingPathComponent("b"))
        _ = try await change(.addRepository(path: a.path, destination: .newGroup(name: "Work"), name: nil))

        guard case .setup(let exported) = try await service.execute(.exportSetup) else { return XCTFail() }
        guard case .plan(let noop) = try await service.execute(.applySetup(exported, dryRun: false, prune: true)) else { return XCTFail() }
        XCTAssertEqual(noop.changes, [])

        var document = exported
        document.groups.append(SetupGroup(name: "Side", color: "teal", repositories: [SetupRepository(path: b.path, name: "Bee")]))
        guard case .plan(let dry) = try await service.execute(.applySetup(document, dryRun: true, prune: false)) else { return XCTFail() }
        XCTAssertTrue(dry.dryRun)
        XCTAssertTrue(dry.changes.contains("Create group \"Side\""))
        XCTAssertEqual(store.groups.count, 1, "a dry run changes nothing")

        guard case .plan(let applied) = try await service.execute(.applySetup(document, dryRun: false, prune: false)) else { return XCTFail() }
        XCTAssertFalse(applied.dryRun)
        XCTAssertEqual(store.groups.map(\.name), ["Work", "Side"])
        XCTAssertEqual(store.repositories.last?.displayName, "Bee")
        let report = try await status()
        XCTAssertEqual(report.groups[1].repositories.first?.branch, "main")

        document.groups.append(SetupGroup(name: "Bad", repositories: [SetupRepository(path: directory.appendingPathComponent("not-a-repo").path)]))
        await expectError(.invalid, .applySetup(document, dryRun: false, prune: false))
        XCTAssertEqual(store.groups.count, 2, "nothing applies when a path isn't a repository")
    }

    func testRespondsOverTheSocketAndRefusesOtherProtocolVersions() async throws {
        let socket = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dfy-\(UUID().uuidString.prefix(8)).sock").path
        service.start(socketPath: socket)
        defer { service.stop() }

        let request = try ControlCoding.encoder().encode(ControlRequest(command: .createGroup(name: "Over the wire", changes: GroupChanges())))
        let replyData = try await Task.detached { try ControlClient.send(request, socketPath: socket, timeout: 10) }.value
        let reply = try ControlCoding.decoder().decode(ControlResponse.self, from: replyData)
        guard case .change(let report) = reply.result else { return XCTFail("\(String(describing: reply.error))") }
        XCTAssertEqual(report.groups.first?.name, "Over the wire")

        let stale = try ControlCoding.encoder().encode(ControlRequest(command: .listGroups, protocolVersion: 99))
        let staleReply = try ControlCoding.decoder().decode(ControlResponse.self, from: await service.respond(to: stale))
        XCTAssertEqual(staleReply.error?.code, .protocolMismatch)

        let garbage = try ControlCoding.decoder().decode(ControlResponse.self, from: await service.respond(to: Data("{}".utf8)))
        XCTAssertEqual(garbage.error?.code, .protocolMismatch)
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("condition not met in \(timeout)s") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
