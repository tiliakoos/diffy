import Foundation
import XCTest
@testable import DiffyCore

final class ControlProtocolTests: XCTestCase {
    func testRequestRoundTripsThroughJSON() throws {
        let request = ControlRequest(command: .updateGroup(
            .repository(.path("/Users/me/code/app")),
            changes: GroupChanges(color: "purple", label: "🔥", hidden: false)
        ))
        let data = try ControlCoding.encoder().encode(request)
        let decoded = try ControlCoding.decoder().decode(ControlRequest.self, from: data)

        XCTAssertEqual(decoded.protocolVersion, ControlProtocol.version)
        XCTAssertEqual(decoded.command, request.command)
    }

    func testSupportDirectoryAndSocketHonourOverrides() {
        let environment = ["DIFFY_SUPPORT_DIR": "/tmp/diffy-copy"]
        XCTAssertEqual(ControlProtocol.supportDirectory(environment: environment).path, "/tmp/diffy-copy")
        XCTAssertEqual(ControlProtocol.socketPath(environment: environment), "/tmp/diffy-copy/diffy.sock")
        XCTAssertEqual(ControlProtocol.stateFileURL(environment: environment).path, "/tmp/diffy-copy/repositories.json")
        XCTAssertTrue(ControlProtocol.hasOverride(environment: environment))

        let socketOnly = ["DIFFY_SOCKET": "/tmp/x.sock"]
        XCTAssertEqual(ControlProtocol.socketPath(environment: socketOnly), "/tmp/x.sock")
        XCTAssertFalse(ControlProtocol.hasOverride(environment: [:]))
        XCTAssertTrue(ControlProtocol.socketPath(environment: [:]).hasSuffix("Application Support/Diffy/diffy.sock"))
    }

    func testColorSpecAcceptsHexAndNames() throws {
        XCTAssertEqual(ColorSpec.hex("purple"), "#AF52DE")
        XCTAssertEqual(ColorSpec.hex(" Purple "), "#AF52DE")
        XCTAssertEqual(ColorSpec.hex("#0a2838"), "#0A2838")
        XCTAssertEqual(ColorSpec.hex("0A2838"), "#0A2838")
        XCTAssertNil(ColorSpec.hex("#12345"))
        XCTAssertNil(ColorSpec.hex("chartreuse"))

        XCTAssertNil(try ColorSpec.badgeColor("none"))
        XCTAssertEqual(try ColorSpec.badgeColor("blue"), "#007AFF")
        XCTAssertThrowsError(try ColorSpec.badgeColor("nope"))

        XCTAssertEqual(try ColorSpec.diffColor("system", systemDefault: "#34C759"), "#34C759")
        XCTAssertEqual(try ColorSpec.diffColor("#00FF00", systemDefault: "#34C759"), "#00FF00")
    }

    func testLabelSpecCountsAnEmojiAsOneCharacter() throws {
        XCTAssertEqual(try LabelSpec.text("🔥"), "🔥")
        XCTAssertEqual(try LabelSpec.text("👩‍💻"), "👩‍💻")
        XCTAssertEqual(try LabelSpec.text(" W "), "W")
        XCTAssertEqual(try LabelSpec.text("AB"), "AB")
        XCTAssertNil(try LabelSpec.text("none"))
        XCTAssertNil(try LabelSpec.text(""))
        XCTAssertThrowsError(try LabelSpec.text("ABC"))
    }

    func testLabelApplyKeepsPositionAndRequiresTextForPosition() throws {
        let current = BadgeLabel(text: "A", position: .trailing)
        XCTAssertEqual(try LabelSpec.apply(text: "B", position: nil, to: current), BadgeLabel(text: "B", position: .trailing))
        XCTAssertEqual(try LabelSpec.apply(text: nil, position: "leading", to: current), BadgeLabel(text: "A", position: .leading))
        XCTAssertNil(try LabelSpec.apply(text: "none", position: nil, to: current))
        XCTAssertEqual(try LabelSpec.apply(text: "Z", position: "after", to: nil), BadgeLabel(text: "Z", position: .trailing))
        XCTAssertThrowsError(try LabelSpec.apply(text: nil, position: "leading", to: nil))
        XCTAssertThrowsError(try LabelSpec.apply(text: nil, position: "sideways", to: current))
    }

    func testPlainTextRefusesControlAndBidiCharactersButKeepsEmojiJoiners() throws {
        XCTAssertEqual(try TextSpec.plain("Work 👩‍💻", what: "A name"), "Work 👩‍💻")
        XCTAssertThrowsError(try TextSpec.plain("a\u{1B}[31m", what: "A name"))
        XCTAssertThrowsError(try TextSpec.plain("a\nb", what: "A name"))
        XCTAssertThrowsError(try TextSpec.plain("evil\u{202E}txt.exe", what: "A name"))
        XCTAssertThrowsError(try TextSpec.plain("x\u{2066}y", what: "A name"))
    }

    func testEditorSpecRoundTrips() throws {
        for editor: EditorPreference in [.systemDefault, .appBundleIdentifier("com.microsoft.VSCode"), .command("code {path}")] {
            XCTAssertEqual(try EditorSpec.parse(EditorSpec.string(for: editor)), editor)
        }
        XCTAssertThrowsError(try EditorSpec.parse("vim"))
        XCTAssertThrowsError(try EditorSpec.parse("app:"))
    }

    func testCommitLimitRange() {
        XCTAssertEqual(try CommitLimitSpec.validate(20), 20)
        XCTAssertThrowsError(try CommitLimitSpec.validate(0))
        XCTAssertThrowsError(try CommitLimitSpec.validate(21))
    }

    func testFileChangesListAConflictOnceAndUseWords() {
        let repo = RepositoryConfig(displayName: "r", path: "/tmp/r", groupID: UUID())
        let summary = RepoDiffSummary(
            repository: repo,
            addedLines: 3,
            removedLines: 1,
            stagedFiles: [
                ChangedFileSummary(path: "a.swift", displayStatus: "A", addedLines: 2, removedLines: 0, section: .staged),
                ChangedFileSummary(path: "c.swift", displayStatus: "!", addedLines: 0, removedLines: 0, section: .staged),
            ],
            unstagedFiles: [
                ChangedFileSummary(path: "c.swift", displayStatus: "!", addedLines: 0, removedLines: 0, section: .unstaged),
                ChangedFileSummary(path: "b.swift", displayStatus: "M", addedLines: 1, removedLines: 1, section: .unstaged),
                ChangedFileSummary(path: "new.txt", displayStatus: "U", addedLines: 0, removedLines: 0, section: .unstaged),
            ],
            branch: .branch("main")
        )

        let files = FileChange.list(from: summary)
        XCTAssertEqual(files.map(\.path), ["a.swift", "c.swift", "b.swift", "new.txt"])
        XCTAssertEqual(files.map(\.status), ["added", "conflict", "modified", "untracked"])
        XCTAssertEqual(files.map(\.staged), [true, true, false, false])

        let status = RepositoryStatus(repository: repo, summary: summary, parentName: nil, pending: false, includeFiles: false)
        XCTAssertEqual(status.branch, "main")
        XCTAssertEqual(status.changedFiles, 4)
        XCTAssertFalse(status.clean)
        XCTAssertNil(status.files)
    }

    func testRepositoryStatusWithoutSummaryIsPendingNotClean() {
        let repo = RepositoryConfig(displayName: "r", path: "/tmp/r", groupID: UUID())
        let status = RepositoryStatus(repository: repo, summary: nil, parentName: nil, pending: false, includeFiles: true)
        XCTAssertTrue(status.pending)
        XCTAssertFalse(status.clean)
        XCTAssertEqual(status.files, [])
    }

    func testGroupInfoReportsSystemColorsAndCounts() {
        let group = RepositoryGroup(
            name: "Work",
            diffColors: DiffColors(additionHex: "#34C759", removalHex: "#123456", badgeBackgroundHex: "#AF52DE"),
            badgeLabel: BadgeLabel(text: "W", position: .trailing)
        )
        let parent = RepositoryConfig(displayName: "app", path: "/tmp/app", groupID: group.id)
        let child = RepositoryConfig(displayName: "feature", path: "/tmp/feature", groupID: group.id, parentRepositoryID: parent.id, isAutoManaged: true)

        let info = GroupInfo(group: group, position: 2, repositories: [parent, child])
        XCTAssertEqual(info.additionColor, "system")
        XCTAssertEqual(info.removalColor, "#123456")
        XCTAssertEqual(info.color, "#AF52DE")
        XCTAssertEqual(info.label, "W")
        XCTAssertEqual(info.labelPosition, "trailing")
        XCTAssertEqual(info.repositoryCount, 1)
        XCTAssertEqual(info.worktreeCount, 1)

        let childInfo = RepositoryInfo(repository: child, groups: [group], repositories: [parent, child])
        XCTAssertEqual(childInfo.kind, .worktree)
        XCTAssertEqual(childInfo.parentName, "app")
        XCTAssertEqual(childInfo.groupName, "Work")
    }

    func testExportListsOnlyUserRowsAndEveryField() throws {
        let group = RepositoryGroup(name: "Work", badgeLabel: BadgeLabel(text: "W", position: .leading))
        let parent = RepositoryConfig(displayName: "app", path: "/tmp/app", editor: .command("code {path}"), groupID: group.id, isHidden: true, dismissedWorktrees: [DismissedWorktree(path: "/tmp/old", branch: "old")])
        let child = RepositoryConfig(displayName: "feature", path: "/tmp/feature", groupID: group.id, parentRepositoryID: parent.id, isAutoManaged: true)

        let document = SetupDocument(groups: [group], repositories: [parent, child])
        XCTAssertEqual(document.groups.count, 1)
        let exported = document.groups[0]
        XCTAssertEqual(exported.color, "none")
        XCTAssertEqual(exported.additionColor, "system")
        XCTAssertEqual(exported.label, "W")
        XCTAssertEqual(exported.hidden, false)
        XCTAssertEqual(exported.repositories.map(\.path), ["/tmp/app"])
        XCTAssertEqual(exported.repositories[0].countInTotals, false)
        XCTAssertEqual(exported.repositories[0].editor, "command:code {path}")
        XCTAssertEqual(exported.repositories[0].hiddenWorktrees, [HiddenWorktreeInfo(path: "/tmp/old", branch: "old")])

        let data = try ControlCoding.encoder().encode(document)
        XCTAssertEqual(try ControlCoding.decoder().decode(SetupDocument.self, from: data), document)
    }

    func testSetupDocumentDecodesAMinimalFile() throws {
        let json = #"{"groups":[{"name":"Work","repositories":[{"path":"~/code/app"}]}]}"#
        let document = try ControlCoding.decoder().decode(SetupDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.version, 1)
        XCTAssertEqual(document.groups[0].repositories[0].path, "~/code/app")
        XCTAssertNil(document.groups[0].color)
    }
}
