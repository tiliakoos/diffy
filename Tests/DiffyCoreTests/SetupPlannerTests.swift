import Foundation
import XCTest
@testable import DiffyCore

final class SetupPlannerTests: XCTestCase {
    private let work = RepositoryGroup(name: "Work", diffColors: DiffColors(additionHex: "#34C759", removalHex: "#FF3B30", badgeBackgroundHex: "#0A2838"))
    private let side = RepositoryGroup(name: "Side", badgeLabel: BadgeLabel(text: "S", position: .trailing), isHidden: true)

    private func state() -> ([RepositoryGroup], [RepositoryConfig]) {
        let app = RepositoryConfig(displayName: "app", path: "/tmp/plan/app", groupID: work.id)
        let feature = RepositoryConfig(displayName: "feature", path: "/tmp/plan/app-feature", groupID: work.id, parentRepositoryID: app.id, isAutoManaged: true)
        let api = RepositoryConfig(displayName: "api", path: "/tmp/plan/api", editor: .appBundleIdentifier("com.example"), groupID: work.id, isHidden: true)
        let notes = RepositoryConfig(displayName: "notes", path: "/tmp/plan/notes", groupID: side.id, recentCommitLimit: 9)
        return ([work, side], [app, feature, api, notes])
    }

    func testExportThenApplyChangesNothing() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: groups, repositories: repositories)
        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: true)
        XCTAssertEqual(plan.changes, [])
        XCTAssertEqual(plan.groups, groups)
        XCTAssertEqual(plan.repositories, repositories)
    }

    func testMachinesExportApplyAndPrune() throws {
        var (groups, repositories) = state()
        let box = Machine(name: "build-box", address: "me@build-box", home: "/home/me")
        repositories.append(RepositoryConfig(displayName: "app", path: "/tmp/plan/app", machineID: box.id, groupID: work.id))
        let export = SetupDocument(groups: groups, repositories: repositories, machines: [box])
        let same = try SetupPlanner.plan(export, groups: groups, repositories: repositories, machines: [box], prune: true)
        XCTAssertEqual(same.changes, [])
        XCTAssertEqual(same.repositories, repositories, "the same path on two machines stays two rows")

        // The same file on a Mac without the machine adds both.
        let fresh = try SetupPlanner.plan(export, groups: groups, repositories: repositories.dropLast(), machines: [], prune: false)
        XCTAssertEqual(fresh.machines.map(\.address), ["me@build-box"])
        XCTAssertEqual(fresh.addedRepositories.map(\.machineID), [fresh.machines[0].id])

        var local = SetupDocument(groups: groups, repositories: repositories.dropLast())
        let kept = try SetupPlanner.plan(local, groups: groups, repositories: repositories, machines: [box], prune: true)
        XCTAssertEqual(kept.machines, [box], "a file that says nothing about machines leaves them")
        local.machines = []
        let pruned = try SetupPlanner.plan(local, groups: groups, repositories: repositories, machines: [box], prune: true)
        XCTAssertEqual(pruned.machines, [])
        XCTAssertFalse(pruned.repositories.contains { $0.machineID != nil })

        let unknown = SetupDocument(groups: [SetupGroup(name: "Work", repositories: [SetupRepository(path: "/x", machine: "nope")])])
        XCTAssertThrowsError(try SetupPlanner.plan(unknown, groups: groups, repositories: repositories, machines: [box], prune: false))
    }

    func testCreatesGroupAndAddsRepositoryWithFields() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: [
            SetupGroup(name: "Clients", color: "purple", label: "🔥", labelPosition: "trailing", repositories: [
                SetupRepository(path: "/tmp/plan/new-client/", name: "Client", countInTotals: false, editor: "command:code {path}", recentCommitLimit: 12),
            ]),
        ])

        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: false)

        let clients = try XCTUnwrap(plan.groups.last)
        XCTAssertEqual(clients.name, "Clients")
        XCTAssertEqual(clients.diffColors.badgeBackgroundHex, "#AF52DE")
        XCTAssertEqual(clients.badgeLabel, BadgeLabel(text: "🔥", position: .trailing))
        XCTAssertEqual(plan.addedRepositories.count, 1)
        let added = plan.addedRepositories[0]
        XCTAssertEqual(added.path, "/tmp/plan/new-client")
        XCTAssertEqual(added.displayName, "Client")
        XCTAssertEqual(added.groupID, clients.id)
        XCTAssertTrue(added.isHidden)
        XCTAssertEqual(added.editor, .command("code {path}"))
        XCTAssertEqual(added.recentCommitLimit, 12)
        XCTAssertEqual(plan.repositories.count, repositories.count + 1)
        XCTAssertTrue(plan.changes.contains("Create group \"Clients\""))
        XCTAssertTrue(plan.changes.contains("Add /tmp/plan/new-client to \"Clients\""))
        XCTAssertTrue(plan.changes.contains("Open Client files with command:code {path}"), "a new row's editor command shows in the plan")
    }

    func testSeparateIsExportedAndAppliedBothWays() throws {
        let group = RepositoryGroup(name: "Work")
        let row = RepositoryConfig(displayName: "app", path: "/code/app", groupID: group.id, origin: "me/app", isKeptSeparate: true)
        var document = SetupDocument(groups: [group], repositories: [row])
        XCTAssertEqual(document.groups[0].repositories?[0].separate, true)
        document.groups[0].repositories?[0].separate = false
        let plan = try SetupPlanner.plan(document, groups: [group], repositories: [row], prune: false)
        XCTAssertFalse(plan.repositories[0].isKeptSeparate)
        XCTAssertEqual(plan.repositories[0].origin, "me/app")
        XCTAssertEqual(plan.changes.count, 1)
    }

    func testMovingARepositoryTakesItsWorktreesAlong() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: [SetupGroup(name: "side", repositories: [SetupRepository(path: "/tmp/plan/app")])])

        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: false)

        XCTAssertEqual(plan.repositories.first { $0.displayName == "app" }?.groupID, side.id)
        XCTAssertEqual(plan.repositories.first { $0.displayName == "feature" }?.groupID, side.id)
        XCTAssertEqual(plan.repositories.first { $0.displayName == "api" }?.groupID, work.id)
        XCTAssertTrue(plan.changes.contains("Move app to \"side\""))
        XCTAssertEqual(plan.groups.count, 2, "\"side\" matches Side case-insensitively")
    }

    func testListingADiscoveredWorktreeTracksItSeparately() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: [SetupGroup(name: "Feature", repositories: [SetupRepository(path: "/tmp/plan/app-feature")])])

        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: false)

        let feature = try XCTUnwrap(plan.repositories.first { $0.path == "/tmp/plan/app-feature" })
        XCTAssertFalse(feature.isAutoManaged)
        XCTAssertNil(feature.parentRepositoryID)
        XCTAssertEqual(feature.groupID, plan.groups.last?.id)
        XCTAssertEqual(feature.id, repositories[1].id, "promoted in place")
        XCTAssertTrue(plan.addedRepositories.isEmpty)
    }

    func testWithoutPruneUnlistedThingsStay() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: [SetupGroup(name: "Work", repositories: [SetupRepository(path: "/tmp/plan/app")])])

        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: false)
        XCTAssertEqual(plan.changes, [])
        XCTAssertEqual(plan.repositories, repositories)
    }

    func testPruneRemovesUnlistedGroupsAndRepositories() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: [SetupGroup(name: "Work", repositories: [SetupRepository(path: "/tmp/plan/app")])])

        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: true)

        XCTAssertEqual(plan.groups.map(\.name), ["Work"])
        XCTAssertEqual(plan.repositories.map(\.displayName), ["app", "feature"])
        XCTAssertTrue(plan.changes.contains("Remove group \"Side\" and stop tracking its 1 repository"))
        XCTAssertTrue(plan.changes.contains("Stop tracking api (/tmp/plan/api)"))
    }

    func testPruneLeavesTheRowsOfAGroupThatDoesNotListThem() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: [SetupGroup(name: "Work", color: "red"), SetupGroup(name: "Side", repositories: [])])

        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: true)

        XCTAssertEqual(plan.repositories.map(\.displayName), ["app", "feature", "api"], "Work keeps its rows; Side listed none")
        XCTAssertEqual(plan.changes, ["Set group \"Work\" color to #FF3B30", "Stop tracking notes (/tmp/plan/notes)"])
    }

    func testOrderFollowsTheFileWithinTheSlotsListedItemsHold() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: [
            SetupGroup(name: "Side"),
            SetupGroup(name: "Work", repositories: [SetupRepository(path: "/tmp/plan/api"), SetupRepository(path: "/tmp/plan/app")]),
        ])

        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: false)

        XCTAssertEqual(plan.groups.map(\.name), ["Side", "Work"])
        XCTAssertEqual(plan.repositories.map(\.displayName), ["api", "feature", "app", "notes"])
        XCTAssertTrue(plan.changes.contains("Order groups: Side, Work"))
        XCTAssertTrue(plan.changes.contains("Order repositories in \"Work\": api, app"))
    }

    func testFieldChangesOnExistingThings() throws {
        let (groups, repositories) = state()
        let document = SetupDocument(groups: [
            SetupGroup(name: "Side", color: "none", additionColor: "#00FF00", label: "none", hidden: false, repositories: [
                SetupRepository(path: "/tmp/plan/notes", name: "Notes", countInTotals: false, editor: "default", recentCommitLimit: 9,
                                hiddenWorktrees: [HiddenWorktreeInfo(path: "/tmp/plan/notes-old", branch: nil)]),
            ]),
        ])

        let plan = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: false)
        let group = try XCTUnwrap(plan.groups.first { $0.id == side.id })
        XCTAssertNil(group.badgeLabel)
        XCTAssertFalse(group.isHidden)
        XCTAssertEqual(group.diffColors.additionHex, "#00FF00")
        let notes = try XCTUnwrap(plan.repositories.first { $0.path == "/tmp/plan/notes" })
        XCTAssertEqual(notes.displayName, "Notes")
        XCTAssertTrue(notes.isHidden)
        XCTAssertEqual(notes.dismissedWorktrees, [DismissedWorktree(path: "/tmp/plan/notes-old", branch: nil)])
        XCTAssertEqual(plan.changes, [
            "Set group \"Side\" diff colors to #00FF00 / #FF3B30",
            "Clear group \"Side\" label",
            "Show group \"Side\" in the menu bar",
            "Rename notes to Notes",
            "Stop counting Notes in its group's totals",
            "Set hidden worktrees under Notes: /tmp/plan/notes-old",
        ])
    }

    func testInvalidFilesAreRejectedWithContext() {
        let (groups, repositories) = state()
        func error(_ document: SetupDocument) -> String? {
            do {
                _ = try SetupPlanner.plan(document, groups: groups, repositories: repositories, prune: false)
                return nil
            } catch {
                return (error as? ControlError)?.message
            }
        }

        XCTAssertEqual(error(SetupDocument(groups: [SetupGroup(name: "A"), SetupGroup(name: "a")])), "The file lists the group \"a\" twice.")
        XCTAssertEqual(error(SetupDocument(groups: [SetupGroup(name: " ")])), "Every group needs a name.")
        XCTAssertTrue(error(SetupDocument(groups: [SetupGroup(name: "A", repositories: [SetupRepository(path: "code/app")])]))?.contains("must be absolute") == true)
        XCTAssertTrue(error(SetupDocument(groups: [SetupGroup(name: "A", color: "nope")]))?.hasPrefix("In group \"A\":") == true)
        XCTAssertTrue(error(SetupDocument(groups: [SetupGroup(name: "A", repositories: [SetupRepository(path: "/x"), SetupRepository(path: "/x/")])]))?.contains("twice") == true)
        XCTAssertTrue(error(SetupDocument(version: 2, groups: []))?.contains("version 2") == true)
        XCTAssertTrue(error(SetupDocument(groups: [SetupGroup(name: "A\u{1B}[2J")]))?.contains("control characters") == true)
        XCTAssertTrue(error(SetupDocument(groups: [SetupGroup(name: "A", repositories: [SetupRepository(path: "/x", name: "a\rb")])]))?.contains("control characters") == true)
        XCTAssertTrue(error(SetupDocument(groups: [SetupGroup(name: "A", repositories: [SetupRepository(path: "/x", editor: "command:rm\n")])]))?.contains("control characters") == true)
    }
}
