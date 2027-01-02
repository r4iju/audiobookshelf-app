import XCTest

final class ScrollTrailTests: XCTestCase {
    private func away(after places: [Double], top: Double = -140, end: Double = 3000) -> Bool {
        var trail = ScrollTrail()
        for place in places { trail.pass(place, from: top, to: end) }
        return trail.away
    }

    func testTabsLeaveOnTheWayDownAndComeBackOnTheWayUp() {
        XCTAssertTrue(away(after: [-140, 0, 100]))
        XCTAssertFalse(away(after: [-140, 0, 900, 860]))
        XCTAssertTrue(away(after: [-140, 0, 900, 880]), "A finger that settles is not on its way up")
        XCTAssertFalse(away(after: [-140, 0, 900, 200, -140]))
    }

    func testAPageFoundPartwayDownHasNotMoved() {
        XCTAssertFalse(away(after: [900, 910]))
        XCTAssertTrue(away(after: [900, 940]))
    }

    /// The page springs back by itself there.
    func testTheEndsOfThePageAreNoDirection() {
        XCTAssertTrue(away(after: [-140, 2000, 3100, 3010]))
        XCTAssertFalse(away(after: [-140, -300, -140]))
    }

    func testAPageThatIsTooShortToHideAnythingKeepsItsTabs() {
        XCTAssertFalse(away(after: [-140, 0, 60], end: 60))
    }

    func testAPageThatGetsShorterWithoutItsTabsDoesNotCallThemBack() {
        var trail = ScrollTrail()
        for place in [-140.0, 0] { trail.pass(place, from: -140, to: 200) }
        trail.pass(40, from: -96, to: 200)
        XCTAssertTrue(trail.away)
    }

    func testAListThatTurnsOutShorterHasNotMoved() {
        var trail = ScrollTrail()
        for place in [-140.0, 2000, 3000] { trail.pass(place, from: -140, to: 3000) }
        trail.pass(2800, from: -140, to: 2800)
        XCTAssertTrue(trail.away)
    }
}
