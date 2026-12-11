import Combine
import Foundation
import XCTest
import DiffyCore
@testable import Diffy

/// The store surface the CLI relies on: throwing adds, batch replace, refresh tracking.
@MainActor
final class DiffyStoreControlTests: XCTestCase {
    func testInsertRepositoryThrowsWithoutSettingTheWindowError() throws {
        let directory = try TestGit.temporaryDirectory(self)
        let store = DiffyStore(storageURL: directory.appendingPathComponent("repositories.json"))

        XCTAssertThrowsError(try store.insertRepository(path: directory.appendingPathComponent("missing").path, destination: .newGroup))
        XCTAssertNil(store.lastAddError)
        XCTAssertTrue(store.groups.isEmpty)

        XCTAssertThrowsError(try store.insertRepository(path: directory.path, destination: .existingGroup(UUID())))
        XCTAssertNil(store.lastAddError)

        store.addRepository(path: directory.appendingPathComponent("missing").path, destination: .newGroup)
        XCTAssertNotNil(store.lastAddError, "the window's add path still reports through lastAddError")
    }

    func testInsertRepositoryNamesTheNewGroupAndRowAndTracksItsFirstRefresh() async throws {
        let directory = try TestGit.temporaryDirectory(self)
        let repo = try TestGit.makeRepository(at: directory.appendingPathComponent("app"))
        let store = DiffyStore(storageURL: directory.appendingPathComponent("repositories.json"))
        defer { store.stop() }

        let row = try store.insertRepository(path: repo.path, destination: .newGroup, newGroupName: "Work", displayName: "App")

        XCTAssertEqual(store.groups.map(\.name), ["Work"])
        XCTAssertEqual(row.displayName, "App")
        XCTAssertTrue(store.isRefreshing(row.id), "the first refresh is in flight")
        XCTAssertThrowsError(try store.insertRepository(path: repo.path, destination: .newGroup)) { error in
            XCTAssertEqual(error.localizedDescription, "This path is already tracked.")
        }

        await store.waitForRefreshes(of: { store.repositories.map(\.id) }, timeout: 10)
        XCTAssertFalse(store.isRefreshing(row.id))
        XCTAssertEqual(store.summaries[row.id]?.branch, .branch("main"))
    }

    func testReplaceConfigurationSwapsEverythingInOnePublishAndSave() async throws {
        let directory = try TestGit.temporaryDirectory(self)
        let kept = try TestGit.makeRepository(at: directory.appendingPathComponent("kept"))
        let gone = try TestGit.makeRepository(at: directory.appendingPathComponent("gone"))
        let added = try TestGit.makeRepository(at: directory.appendingPathComponent("added"))
        let storageURL = directory.appendingPathComponent("repositories.json")
        let store = DiffyStore(storageURL: storageURL)
        defer { store.stop() }
        let keptRow = try store.insertRepository(path: kept.path, destination: .newGroup)
        let goneRow = try store.insertRepository(path: gone.path, destination: .newGroup)
        await store.waitForRefreshes(of: { store.repositories.map(\.id) }, timeout: 10)

        let newGroup = RepositoryGroup(name: "Together")
        var movedRow = keptRow
        movedRow.groupID = newGroup.id
        let addedRow = RepositoryConfig(displayName: "added", path: added.path, groupID: newGroup.id)

        var groupPublishes = 0
        var repositoryPublishes = 0
        let groupsSink = store.$groups.dropFirst().sink { _ in groupPublishes += 1 }
        let repositoriesSink = store.$repositories.dropFirst().sink { _ in repositoryPublishes += 1 }
        defer {
            groupsSink.cancel()
            repositoriesSink.cancel()
        }

        store.replaceConfiguration(groups: [newGroup], repositories: [movedRow, addedRow])

        XCTAssertEqual(groupPublishes, 1)
        XCTAssertEqual(repositoryPublishes, 1)
        XCTAssertEqual(store.groups, [newGroup])
        XCTAssertEqual(store.repositories.map(\.id), [keptRow.id, addedRow.id])
        XCTAssertNil(store.summaries[goneRow.id])
        XCTAssertEqual(store.summaries[keptRow.id]?.repository.groupID, newGroup.id)

        let saved = try StoredStateMigration.decode(Data(contentsOf: storageURL))
        XCTAssertEqual(saved.groups, [newGroup])
        XCTAssertEqual(saved.repositories.map(\.id), [keptRow.id, addedRow.id])

        await store.waitForRefreshes(of: { store.repositories.map(\.id) }, timeout: 10)
        XCTAssertEqual(store.summaries[addedRow.id]?.branch, .branch("main"), "a new row gets its first refresh")
    }
}
