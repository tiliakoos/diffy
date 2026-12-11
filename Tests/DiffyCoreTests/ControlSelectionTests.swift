import Foundation
import XCTest
@testable import DiffyCore

final class ControlSelectionTests: XCTestCase {
    private let work = RepositoryGroup(name: "Work")
    private let personal = RepositoryGroup(name: "Personal")

    private func rows() -> [RepositoryConfig] {
        [
            RepositoryConfig(displayName: "app", path: "/tmp/diffy-sel/app", groupID: work.id),
            RepositoryConfig(displayName: "notes", path: "/tmp/diffy-sel/notes", groupID: personal.id),
            RepositoryConfig(displayName: "App", path: "/tmp/diffy-sel/other/app", groupID: personal.id),
            RepositoryConfig(displayName: "Café", path: "/tmp/diffy-sel/cafe", groupID: personal.id),
        ]
    }

    func testRepositoryByPathNameAndID() throws {
        let rows = rows()
        XCTAssertEqual(try ControlSelection.repository(.path("/tmp/diffy-sel/notes"), in: rows).id, rows[1].id)
        XCTAssertEqual(try ControlSelection.repository(.name("NOTES"), in: rows).id, rows[1].id)
        XCTAssertEqual(try ControlSelection.repository(.name("cafe"), in: rows).id, rows[3].id)
        XCTAssertEqual(try ControlSelection.repository(.name(rows[0].id.uuidString), in: rows).id, rows[0].id)
    }

    func testAmbiguousRepositoryNameListsCandidates() {
        XCTAssertThrowsError(try ControlSelection.repository(.name("app"), in: rows())) { error in
            let control = error as? ControlError
            XCTAssertEqual(control?.code, .ambiguous)
            XCTAssertTrue(control?.message.contains("/tmp/diffy-sel/other/app") == true)
        }
    }

    func testUnknownRepositoryIsNotFound() {
        XCTAssertThrowsError(try ControlSelection.repository(.path("/nowhere"), in: rows())) { error in
            XCTAssertEqual((error as? ControlError)?.code, .notFound)
        }
        XCTAssertThrowsError(try ControlSelection.repository(.name("nope"), in: rows())) { error in
            XCTAssertEqual((error as? ControlError)?.code, .notFound)
        }
    }

    func testGroupByNameIDAndRepository() throws {
        let groups = [work, personal]
        XCTAssertEqual(try ControlSelection.group(.name("work"), groups: groups, repositories: rows()).id, work.id)
        XCTAssertEqual(try ControlSelection.group(.name(personal.id.uuidString), groups: groups, repositories: rows()).id, personal.id)
        XCTAssertEqual(try ControlSelection.group(.repository(.name("notes")), groups: groups, repositories: rows()).id, personal.id)
    }

    func testDuplicateGroupNamesAreAmbiguous() {
        let twin = RepositoryGroup(name: "work")
        XCTAssertThrowsError(try ControlSelection.group(.name("Work"), groups: [work, twin], repositories: [])) { error in
            XCTAssertEqual((error as? ControlError)?.code, .ambiguous)
        }
    }

    func testWorkingTreeRootWalksUpToTheNearestGitEntry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diffy-root-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        let nested = repo.appendingPathComponent("Sources/Deep")
        let worktree = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "gitdir: /elsewhere\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        XCTAssertEqual(WorkingTreeRoot.containing(nested.path), repo.standardizedFileURL.path)
        XCTAssertEqual(WorkingTreeRoot.containing(repo.path), repo.standardizedFileURL.path)
        XCTAssertEqual(WorkingTreeRoot.containing(worktree.path), worktree.standardizedFileURL.path)
        XCTAssertNil(WorkingTreeRoot.containing(root.path))
    }
}
