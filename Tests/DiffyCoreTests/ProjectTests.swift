import XCTest
@testable import DiffyCore

final class ProjectTests: XCTestCase {
    private let group = UUID()

    private func row(_ name: String, origin: String? = nil, on machine: UUID? = nil, under parent: RepositoryConfig? = nil, separate: Bool = false) -> RepositoryConfig {
        RepositoryConfig(
            displayName: name, path: "/code/\(name)", machineID: machine, groupID: group,
            parentRepositoryID: parent?.id, isAutoManaged: parent != nil, origin: origin, isKeptSeparate: separate
        )
    }

    func testEveryWayToWriteARemoteIsOneIdentityWithoutCredentials() {
        for url in [
            "git@github.com:Me/App.git\n", "https://github.com/me/app", "https://me:s3cret@github.com/me/app.git/",
            "ssh://git@github.com:22/me/app.git", "github-work:me/app.git", "git://github.com/me/app",
        ] {
            XCTAssertEqual(OriginURL.identity(url), "me/app", url)
        }
        XCTAssertEqual(OriginURL.identity("git@build-box:app.git"), "build-box/app", "one name alone is too little to match on")
        XCTAssertEqual(OriginURL.identity("https://s3cret@example.com/app"), "example.com/app")
        XCTAssertEqual(OriginURL.identity("/srv/git/app.git"), "srv/git/app")
        XCTAssertEqual(OriginURL.identity("file:///srv/git/app.git"), "srv/git/app")
        for url in ["", "../app", "https://github.com", "/"] { XCTAssertNil(OriginURL.identity(url), url) }
    }

    func testCheckoutsWithOneOriginGatherWhereTheFirstOneIs() {
        let box = UUID()
        let staging = row("app-staging", origin: "me/app"), docs = row("docs", origin: "me/docs")
        let app = row("App", origin: "me/app", on: box), fix = row("fix", under: app)
        let projects = Project.projects(in: [staging, docs, app, fix])

        XCTAssertEqual(projects.map(\.name), ["App", "docs"], "named after the checkout called what the repository is called")
        XCTAssertEqual(projects[0].checkouts.map(\.displayName), ["app-staging", "App", "fix"])
        XCTAssertEqual(projects[0].id, staging.id)
        XCTAssertEqual(projects[0].roots, [staging, app])
    }

    func testRowsWithoutAnOriginOrKeptSeparateStandAlone() {
        let rows = [row("a"), row("b"), row("c", origin: "me/c"), row("c2", origin: "me/c", separate: true), row("c3", origin: "me/c", separate: true)]
        XCTAssertEqual(Project.projects(in: rows).map(\.name), ["a", "b", "c", "c2", "c3"])
    }

    func testOldFilesDecodeAndNewFieldsSurviveARoundTrip() throws {
        let kept = row("c", origin: "me/c", separate: true)
        XCTAssertEqual(try JSONDecoder().decode(RepositoryConfig.self, from: JSONEncoder().encode(kept)), kept)
        let plain = try JSONEncoder().encode(row("a"))
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("isKeptSeparate"))
        XCTAssertNil(try JSONDecoder().decode(RepositoryConfig.self, from: plain).origin)
    }
}
