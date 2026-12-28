import XCTest
@testable import Diffy

final class PlatterReorderTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID()

    /// Three cards with 6 pt gaps: `b` is 96 pt tall, the others 50.
    private var frames: [UUID: CGRect] {
        [
            a: CGRect(x: 0, y: 0, width: 300, height: 50),
            b: CGRect(x: 0, y: 56, width: 300, height: 96),
            c: CGRect(x: 0, y: 158, width: 300, height: 50),
        ]
    }

    func testDraggingACardShiftsTheOnesItPasses() throws {
        var drag = try XCTUnwrap(PlatterReorder(id: b, siblings: [a, b, c], frames: frames, spacing: 6, scrollOffset: 0))

        drag.pointerTranslation = -20 // b's top edge at 36, still below a's middle (25)
        XCTAssertEqual(drag.targetIndex(scrollOffset: 0), 1)
        drag.pointerTranslation = -80 // clamped to -56: top edge at 0, past a's middle
        XCTAssertEqual(drag.targetIndex(scrollOffset: 0), 0)
        XCTAssertEqual(drag.offset(for: b, scrollOffset: 0), -56, "clamped at the top")
        XCTAssertEqual(drag.offset(for: a, scrollOffset: 0), 102, "a slides down by b's height plus a gap")
        XCTAssertEqual(drag.offset(for: c, scrollOffset: 0), 0)
        XCTAssertEqual(drag.restingTranslation(for: 0), -56)
        XCTAssertEqual(drag.order(droppingAt: 0), [b, a, c])
    }

    func testNothingToDragAmongOneCardOrWithoutAFrame() {
        XCTAssertNil(PlatterReorder(id: a, siblings: [a], frames: frames, spacing: 6, scrollOffset: 0))
        XCTAssertNil(PlatterReorder(id: a, siblings: [a, UUID()], frames: frames, spacing: 6, scrollOffset: 0))
    }

    func testScrollingDuringADragCountsTowardTheTranslation() throws {
        var drag = try XCTUnwrap(PlatterReorder(id: a, siblings: [a, b, c], frames: frames, spacing: 6, scrollOffset: 10))
        drag.pointerTranslation = 20

        XCTAssertEqual(drag.translation(scrollOffset: 110), 120)
        XCTAssertEqual(drag.targetIndex(scrollOffset: 110), 1)
        XCTAssertEqual(drag.translation(scrollOffset: 1000), 158, "never past the last card")
        XCTAssertEqual(drag.targetIndex(scrollOffset: 1000), 2)
        XCTAssertEqual(drag.restingTranslation(for: 2), 158)
    }
}
