import XCTest

final class ScrollTrailTests: XCTestCase {
    private func away(after places: [Double], top: Double = -140, end: Double = 3000) -> Bool {
        var trail = ScrollTrail()
        for place in places { trail.pass(place, from: top, to: end, scrolling: true) }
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
        for place in [-140.0, 0] { trail.pass(place, from: -140, to: 200, scrolling: true) }
        trail.pass(40, from: -96, to: 200, scrolling: true)
        XCTAssertTrue(trail.away)
    }

    func testAPageLaidOutAnewHasNotMoved() {
        var trail = ScrollTrail()
        trail.pass(900, from: -140, to: 3000, scrolling: false)
        trail.pass(1400, from: -60, to: 5000, scrolling: false)
        XCTAssertFalse(trail.away, "Turning the device is no scrolling")
        for place in [1410.0, 1450] { trail.pass(place, from: -60, to: 5000, scrolling: true) }
        XCTAssertTrue(trail.away)
    }

    func testAListThatTurnsOutShorterHasNotMoved() {
        var trail = ScrollTrail()
        for place in [-140.0, 2000, 3000] { trail.pass(place, from: -140, to: 3000, scrolling: true) }
        trail.pass(2800, from: -140, to: 2800, scrolling: true)
        XCTAssertTrue(trail.away)
    }
}
