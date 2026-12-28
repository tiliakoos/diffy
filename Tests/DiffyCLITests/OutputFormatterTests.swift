import DiffyCore
import Foundation
import XCTest
@testable import DiffyCLI

final class OutputFormatterTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testStatusShowsGroupsRowsStatesAndFiles() {
        let group = RepositoryGroup(name: "Work", diffColors: DiffColors(additionHex: "#34C759", removalHex: "#FF3B30", badgeBackgroundHex: "#AF52DE"), isHidden: true)
        let app = RepositoryConfig(displayName: "app", path: "/code/app", groupID: group.id)
        let fix = RepositoryConfig(displayName: "fix", path: "/code/fix", groupID: group.id, parentRepositoryID: app.id, isAutoManaged: true)
        let quiet = RepositoryConfig(displayName: "quiet", path: "/code/quiet", groupID: group.id, isHidden: true)
        let broken = RepositoryConfig(displayName: "broken", path: "/code/broken", groupID: group.id)
        let appSummary = RepoDiffSummary(
            repository: app, addedLines: 5, removedLines: 2,
            unstagedFiles: [ChangedFileSummary(path: "a.swift", displayStatus: "M", addedLines: 5, removedLines: 2, section: .unstaged),
                            ChangedFileSummary(path: "logo.png", displayStatus: "U", addedLines: 0, removedLines: 0, section: .unstaged, isBinary: true)],
            refreshedAt: now.addingTimeInterval(-7200), branch: .branch("main")
        )
        let report = StatusReport(groups: [GroupStatus(
            group: GroupInfo(group: group, position: 1, repositories: [app, fix, quiet, broken]),
            added: 5, removed: 2,
            repositories: [
                RepositoryStatus(repository: app, summary: appSummary, parentName: nil, pending: false, includeFiles: true),
                RepositoryStatus(repository: fix, summary: RepoDiffSummary(repository: fix, branch: .branch("fix")), parentName: "app", pending: false, includeFiles: true),
                RepositoryStatus(repository: quiet, summary: nil, parentName: nil, pending: true, includeFiles: false),
                RepositoryStatus(repository: broken, summary: RepoDiffSummary(repository: broken, errorMessage: "Folder not found\nmore"), parentName: nil, pending: false, includeFiles: false),
            ]
        )])

        XCTAssertEqual(OutputFormatter.status(report, now: now), """
        Work  +5 -2  (hidden from the menu bar)
          app (main)  +5 -2  2 files  changed 2h ago
              modified  a.swift  +5 -2
              untracked logo.png  binary
            └ fix  ✓ clean
          quiet  reading…  [not counted in totals]
          broken  error: Folder not found
        """)
    }

    func testCheckoutsOfOneProjectAreListedUnderItsName() {
        let group = RepositoryGroup(name: "Work")
        let box = Machine(name: "build-box", address: "me@build-box")
        let here = RepositoryConfig(displayName: "app", path: "/code/app", groupID: group.id, origin: "me/app")
        let there = RepositoryConfig(displayName: "app", path: "/srv/app", machineID: box.id, groupID: group.id, origin: "me/app")
        let docs = RepositoryConfig(displayName: "docs", path: "/code/docs", groupID: group.id)
        let projects = Project.projects(in: [here, docs, there])
        let rows = projects.flatMap { project in project.checkouts.map { (project, $0) } }
        let report = StatusReport(groups: [GroupStatus(
            group: GroupInfo(group: group, position: 1, repositories: [here, docs, there]), added: 7, removed: 0,
            repositories: rows.map { project, row in
                RepositoryStatus(
                    repository: row,
                    summary: RepoDiffSummary(repository: row, addedLines: row.id == there.id ? 7 : 0, unstagedFiles: row.id == there.id
                        ? [ChangedFileSummary(path: "a", displayStatus: "M", addedLines: 7, removedLines: 0, section: .unstaged)] : [],
                        refreshedAt: now),
                    parentName: nil, pending: false, includeFiles: false,
                    machine: row.machineID == nil ? nil : MachineInfo(machine: box, status: .connected, live: true, error: nil, lastSeen: nil, repositoryCount: 1),
                    project: project
                )
            }
        )])
        XCTAssertEqual(OutputFormatter.status(report, now: now), """
        Work  +7 -0
          app  +7 -0
            app  ✓ clean
            app [build-box]  +7 -0  1 file
          docs  ✓ clean
        """)

        let infos = rows.map { RepositoryInfo(repository: $1, groups: [group], repositories: [here, docs, there], machines: [box], project: $0) }
        XCTAssertEqual(OutputFormatter.repositories(infos), """
        Work
          app
            app  /code/app
            app  build-box:/srv/app
          docs  /code/docs
        """)
    }

    func testBinaryOnlyChangesAndQuietGroupHeader() {
        let group = RepositoryGroup(name: "Art")
        let repo = RepositoryConfig(displayName: "assets", path: "/code/assets", groupID: group.id)
        let summary = RepoDiffSummary(repository: repo, unstagedFiles: [ChangedFileSummary(path: "logo.png", displayStatus: "M", addedLines: 0, removedLines: 0, section: .unstaged, isBinary: true)], refreshedAt: now, branch: .branch("main"))
        let report = StatusReport(groups: [GroupStatus(
            group: GroupInfo(group: group, position: 1, repositories: [repo]), added: 0, removed: 0,
            repositories: [RepositoryStatus(repository: repo, summary: summary, parentName: nil, pending: false, includeFiles: false)]
        )])
        XCTAssertEqual(OutputFormatter.status(report, now: now), "Art\n  assets (main)  1 binary file")
    }

    func testEmptyAndPlanAndHistory() {
        XCTAssertTrue(OutputFormatter.status(StatusReport(groups: []), now: now).contains("diffy repo add"))
        XCTAssertEqual(OutputFormatter.plan(ApplyReport(dryRun: true, changes: ["Create group \"A\""])), "Would change (dry run, nothing applied):\n  • Create group \"A\"")
        XCTAssertEqual(OutputFormatter.plan(ApplyReport(dryRun: false, changes: [])), "Nothing to change; Diffy already matches the file.")

        let commits = [
            RecentCommitSummary(sha: "aaaaaaa1", shortSHA: "aaaaaaa", subject: "Local work", committedAt: now.addingTimeInterval(-300), publicationStatus: .localOnly("origin/main")),
            RecentCommitSummary(sha: "bbbbbbb2", shortSHA: "bbbbbbb", subject: "Shipped", committedAt: now.addingTimeInterval(-86_400 * 3), publicationStatus: .onUpstream("origin/main")),
        ]
        let history = HistoryReport(repositoryName: "app", path: "/code/app", limit: 5, commits: commits)
        XCTAssertEqual(OutputFormatter.history(history, now: now), """
        app: last 2 commits, 1 not on origin/main
        ↑ aaaaaaa  5m    Local work
          bbbbbbb  3d    Shipped
        """)
    }

    func testJSONOutputIsThePayloadAndErrorsHaveACode() throws {
        let json = OutputFormatter.json(for: .change(ChangeReport(message: "Done.")))
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        XCTAssertEqual(object?["message"] as? String, "Done.")

        let error = try JSONSerialization.jsonObject(with: Data(OutputFormatter.errorJSON(code: "notFound", message: "No group").utf8)) as? [String: [String: String]]
        XCTAssertEqual(error?["error"]?["code"], "notFound")
    }

    func testAges() {
        XCTAssertEqual(OutputFormatter.age(now.addingTimeInterval(-30), now: now), "30s")
        XCTAssertEqual(OutputFormatter.age(now.addingTimeInterval(-3600 * 5), now: now), "5h")
        XCTAssertEqual(OutputFormatter.age(now.addingTimeInterval(-86_400 * 20), now: now), "2w")
        XCTAssertEqual(OutputFormatter.age(now.addingTimeInterval(-86_400 * 400), now: now), "1y")
    }

    func testEnclosingAppIsFoundThroughHelpers() {
        XCTAssertEqual(AppConnection.enclosingApp(executable: URL(fileURLWithPath: "/Applications/Diffy.app/Contents/Helpers/diffy"))?.path, "/Applications/Diffy.app")
        XCTAssertNil(AppConnection.enclosingApp(executable: URL(fileURLWithPath: "/usr/local/bin/diffy")))
    }
}
