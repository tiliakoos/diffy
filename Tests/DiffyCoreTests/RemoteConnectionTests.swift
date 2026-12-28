import Foundation
import XCTest
@testable import DiffyCore

/// Runs the real helper on this Mac in place of ssh. macOS has no inotify, so change reports
/// are Linux-only and not covered here.
final class RemoteConnectionTests: XCTestCase {
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [RemoteConnection.Event] = []
        let arrived = DispatchSemaphore(value: 0)

        func add(_ event: RemoteConnection.Event) {
            lock.withLock { all.append(event) }
            arrived.signal()
        }

        var last: RemoteConnection.Event? { lock.withLock { all.last } }
    }

    private func connect(_ command: String) -> (RemoteConnection, Events) {
        let events = Events()
        let connection = RemoteConnection(address: "me@build-box", command: ("/bin/sh", ["-c", command]), timeout: 20) { events.add($0) }
        addTeardownBlock { connection.stop() }
        connection.start()
        XCTAssertEqual(events.arrived.wait(timeout: .now() + 20), .success)
        return (connection, events)
    }

    private func makeRepository() throws -> URL {
        let url = URL(fileURLWithPath: canonicalPath(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("DiffyRemote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("sub"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        for arguments in [["init", "-q", "-b", "main"], ["config", "user.email", "a@example.com"], ["config", "user.name", "A"]] {
            _ = try GitProcessRunner().run(GitCommand(arguments: ["-C", url.path] + arguments))
        }
        try "one\ntwo\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try GitProcessRunner().run(GitCommand(arguments: ["-C", url.path, "add", "."]))
        _ = try GitProcessRunner().run(GitCommand(arguments: ["-C", url.path, "commit", "-qm", "first"]))
        return url
    }

    func testReadsARepositoryExactlyAsTheLocalClientDoes() throws {
        let repo = try makeRepository()
        try "one\n2\n3\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "no newline at end".write(to: repo.appendingPathComponent("sub/ünï code.txt"), atomically: true, encoding: .utf8)
        try Data([1, 0, 2]).write(to: repo.appendingPathComponent("blob.bin"))
        try Data(repeating: 65, count: 1_000_001).write(to: repo.appendingPathComponent("huge.txt"))
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("link").path, withDestinationPath: "nowhere")

        // Text a login script prints must not confuse anything.
        let (connection, events) = connect("echo Welcome; " + RemoteConnection.helperCommand)
        guard case .ready(let hello) = events.last else { return XCTFail("\(String(describing: events.last))") }
        XCTAssertFalse(hello.live)

        let row = RepositoryConfig(displayName: "r", path: repo.path, machineID: UUID(), groupID: UUID())
        let remote = GitClient(remote: connection)
        XCTAssertEqual(try remote.summarize(row), try GitClient().summarize(row))
        XCTAssertEqual(try remote.summarize(row).unstagedFiles.count, 5)
        XCTAssertEqual(try remote.recentCommits(row), try GitClient().recentCommits(row))
        XCTAssertEqual(try remote.discoverWorktrees(parentPath: repo.path).map(\.path), [repo.path])
        XCTAssertEqual(try connection.resolve(repo.path + "/sub"), repo.path)
        XCTAssertThrowsError(try connection.resolve("/"))

        // A repository's own problem is git's error, not the machine's.
        let gone = RepositoryConfig(displayName: "gone", path: repo.path + "/nope", machineID: UUID(), groupID: UUID())
        XCTAssertThrowsError(try remote.summarize(gone)) { XCTAssertTrue($0 is GitClientError, "\($0)") }

        connection.stop()
        XCTAssertThrowsError(try remote.summarize(row)) { XCTAssertTrue($0 is MachineUnavailable, "\($0)") }
    }

    func testAMachineThatStopsAnsweringReleasesItsCallers() throws {
        let hello = #"{"hello":{"home":"/home/me","git":true,"live":true}}"#
        let events = Events()
        let connection = RemoteConnection(address: "x", command: ("/bin/sh", ["-c", "echo '\(hello)'; cat >/dev/null"]), timeout: 0.3) { events.add($0) }
        addTeardownBlock { connection.stop() }
        connection.start()
        XCTAssertEqual(events.arrived.wait(timeout: .now() + 10), .success)
        XCTAssertThrowsError(try connection.findRepositories()) { XCTAssertTrue($0 is MachineUnavailable) }
        XCTAssertEqual(events.arrived.wait(timeout: .now() + 10), .success)
        guard case .closed = events.last else { return XCTFail("still open") }
    }

    func testExplainsWhySSHGaveUp() {
        func explain(_ text: String, _ status: Int32 = 255) -> MachineUnavailable {
            RemoteConnection.explain(text, status: status, address: "me@build-box")
        }
        XCTAssertTrue(explain("me@build-box: Permission denied (publickey).").needsAttention)
        XCTAssertTrue(explain("Host key verification failed.").message.contains("ssh me@build-box"))
        XCTAssertTrue(explain("bash: line 1: exec: python3: not found", 127).message.contains("python3"))
        XCTAssertFalse(explain("ssh: connect to host build-box port 22: Operation timed out").needsAttention)
    }

    func testMachineNamesAndAddresses() throws {
        XCTAssertEqual(MachineSpec.defaultName(for: "me@build-box.example.com"), "build-box")
        XCTAssertEqual(MachineSpec.defaultName(for: "ssh://me@lab:2222"), "lab")
        XCTAssertEqual(MachineSpec.defaultName(for: "me@192.0.2.7"), "192.0.2.7")
        for bad in ["-oProxyCommand=x", "me@box whoami", "", "a\nb"] {
            XCTAssertThrowsError(try MachineSpec.address(bad), bad)
        }
        for bad in ["build box", "a:b", "a/b", "~x", ""] {
            XCTAssertThrowsError(try MachineSpec.name(bad), bad)
        }
        let arguments = RemoteConnection.sshArguments(address: "me@build-box")
        XCTAssertEqual(arguments.suffix(3).first, "--", "the address can't be read as an option")
        XCTAssertTrue(arguments.contains("BatchMode=yes"))
    }

    func testTheSamePathOnTwoMachinesIsTwoCheckouts() {
        let parent = RepositoryConfig(displayName: "app", path: "/srv/app", machineID: UUID(), groupID: UUID())
        let local = RepositoryConfig(displayName: "feature", path: "/srv/feature", groupID: UUID())
        let entries = [
            WorktreeEntry(path: "/srv/app", branch: .branch("main")),
            WorktreeEntry(path: "/srv/feature", branch: .branch("feature")),
        ]
        let children = WorktreeInventoryPolicy.desiredAutoManagedChildren(parent: parent, repositories: [local, parent], entries: entries)
        XCTAssertEqual(children.map(\.entry.path), ["/srv/feature"], "this Mac's row at that path doesn't claim it")
        var twin = parent
        twin.id = UUID()
        twin.machineID = nil
        XCTAssertEqual(WorktreeInventoryPolicy.duplicateRepositoryIDsToRemove(repositories: [parent, twin]), [])
    }

    func testStoredStateKeepsMachinesAndReadsOlderFiles() throws {
        let machine = Machine(name: "build-box", address: "me@build-box", home: "/home/me")
        let group = RepositoryGroup(name: "Work")
        let row = RepositoryConfig(displayName: "app", path: "/home/me/app", machineID: machine.id, groupID: group.id)
        let state = StoredState(groups: [group], repositories: [row], machines: [machine])
        let decoded = try StoredStateMigration.decode(JSONEncoder().encode(state))
        XCTAssertEqual(decoded.machines, [machine])
        XCTAssertEqual(decoded.repositories, [row])

        let older = try JSONEncoder().encode(StoredState(groups: [group], repositories: []))
        XCTAssertFalse(String(decoding: older, as: UTF8.self).contains("machines"))
        XCTAssertNil(try StoredStateMigration.decode(older).machines)
        XCTAssertEqual(machine.expanded("~/app"), "/home/me/app")
        XCTAssertEqual(machine.abbreviated("/home/me/app"), "~/app")
        XCTAssertEqual(machine.abbreviated("/home/meg"), "/home/meg")
    }
}
