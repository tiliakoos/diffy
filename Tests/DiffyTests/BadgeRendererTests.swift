import XCTest
import SwiftUI
import DiffyCore
@testable import Diffy

final class BadgeRendererTests: XCTestCase {
    @MainActor
    func testPopoverCountsReserveOnlyNonzeroColumns() {
        func width(_ added: Int, _ removed: Int) -> CGFloat {
            NSHostingView(rootView: FileCounts(added: added, removed: removed, isBinary: false,
                                               hidesZero: true, colors: .default)).fittingSize.width
        }
        let both = width(379, 350)
        XCTAssertLessThan(width(6, 0), both)
        XCTAssertEqual(width(6, 0), width(0, 1_234))
        XCTAssertEqual(width(12_500, 9_999), both)
    }

    func testMenuIgnoresBinaryAndBuildOutputWithoutChangingGitSummary() {
        let repo = RepositoryConfig(displayName: "test", path: "/tmp/test", groupID: UUID())
        let binary = ChangedFileSummary(path: "icon.icns", displayStatus: "M", addedLines: 0,
                                        removedLines: 0, section: .staged, isBinary: true)
        let output = ChangedFileSummary(path: "app/build/output.js", displayStatus: "M", addedLines: 50,
                                        removedLines: 3, section: .unstaged)
        var source = output
        source.path = "src/build.swift"
        let summary = RepoDiffSummary(repository: repo, addedLines: 100, removedLines: 6,
                                      stagedFiles: [binary], unstagedFiles: [output, source])
        let menu = summary.menuSummary
        XCTAssertEqual(menu.stagedFiles, [])
        XCTAssertEqual(menu.unstagedFiles, [source])
        XCTAssertEqual(menu.addedLines, 50)
        XCTAssertEqual(menu.removedLines, 3)
        XCTAssertEqual(summary.unstagedFiles.count, 2)
    }

    func testConflictsRemainVisibleEvenInGeneratedOutput() {
        let file = ChangedFileSummary(path: "dist/icon.png", displayStatus: "!", addedLines: 0,
                                      removedLines: 0, section: .unstaged, isBinary: true)
        XCTAssertTrue(file.isVisibleInMenu)
    }

    func testCountTextGroupsBelowTenThousand() {
        XCTAssertEqual(BadgeRenderer.countText(0), "0")
        XCTAssertEqual(BadgeRenderer.countText(999), "999")
        XCTAssertEqual(BadgeRenderer.countText(1108), "1,108")
        XCTAssertEqual(BadgeRenderer.countText(9999), "9,999")
    }

    func testCountTextAbbreviatesFromTenThousand() {
        XCTAssertEqual(BadgeRenderer.countText(10_000), "10k")
        XCTAssertEqual(BadgeRenderer.countText(12_400), "12.4k")
        XCTAssertEqual(BadgeRenderer.countText(12_449), "12.4k")
        XCTAssertEqual(BadgeRenderer.countText(1_000_000), "1,000k")
    }

    @MainActor
    func testModernCleanBadgeIsNarrowerThanCounts() {
        let clean = BadgeRenderer.image(added: 0, removed: 0, colors: .default, interface: .modern)
        let counts = BadgeRenderer.image(added: 1108, removed: 170, colors: .default, interface: .modern)

        XCTAssertLessThan(clean.size.width, counts.size.width)
        XCTAssertGreaterThanOrEqual(clean.size.height, 18)
    }

    @MainActor
    func testLabelWidensTheModernBadge() {
        let plain = BadgeRenderer.image(added: 1, removed: 1, colors: .default, interface: .modern)
        let labelled = BadgeRenderer.image(
            added: 1,
            removed: 1,
            colors: .default,
            badgeLabel: BadgeLabel(text: "S", position: .leading),
            interface: .modern
        )

        XCTAssertGreaterThan(labelled.size.width, plain.size.width)
    }

    @MainActor
    func testBadgeColorDrawsAPillAroundTheCounts() {
        let plain = BadgeRenderer.image(added: 1, removed: 1, colors: .default, interface: .modern)
        let colors = DiffColors(
            additionHex: DiffColors.default.additionHex,
            removalHex: DiffColors.default.removalHex,
            badgeBackgroundHex: "#0433FF"
        )
        let pill = BadgeRenderer.image(added: 1, removed: 1, colors: colors, interface: .modern)
        let clean = BadgeRenderer.image(added: 0, removed: 0, colors: colors, interface: .modern)

        XCTAssertGreaterThan(pill.size.width, plain.size.width)
        XCTAssertEqual(pill.size.height, 22)
        XCTAssertEqual(clean.size.height, pill.size.height)
        XCTAssertGreaterThanOrEqual(clean.size.width, 32)
    }
}
