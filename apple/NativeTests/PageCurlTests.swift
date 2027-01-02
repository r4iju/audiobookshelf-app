import XCTest

final class PageCurlTests: XCTestCase {
    private let width = 400.0, height = 800.0

    func testTheHeldEdgeStaysUnderTheFinger() {
        for grab in stride(from: 80.0, through: 720, by: 160) {
            for across in stride(from: 340.0, through: -60, by: -50) {
                for lift in [-20.0, 0, 20] {
                    let finger = SIMD2(across, grab + lift), held = PageCurl(width: width, height: height, grab: grab, to: finger).place(SIMD2(width, grab))
                    XCTAssertEqual(held.x, finger.x, accuracy: 1, "held at \(grab), finger at \(finger)")
                    XCTAssertEqual(held.y, finger.y, accuracy: 4, "held at \(grab), finger at \(finger)")
                }
            }
        }
    }

    func testAPageThatComesBackBendsUnderTheFinger() {
        for place in stride(from: 10.0, through: width, by: 30) {
            let curl = PageCurl(width: width, height: height, grab: 400, to: SIMD2(width - PageCurl.pull(bendingAt: place, width: width), 400))
            let edge = stride(from: 0, through: width, by: 0.5).map { curl.place(SIMD2($0, 400)).x }.max()
            XCTAssertEqual(edge ?? 0, place, accuracy: 0.5)
        }
    }

    func testTheBoundEdgeNeverLifts() {
        for grab in stride(from: 0.0, through: height, by: 100) {
            for across in stride(from: width, through: -width, by: -40) {
                for lift in stride(from: -600.0, through: 600, by: 200) {
                    let curl = PageCurl(width: width, height: height, grab: grab, to: SIMD2(across, grab + lift))
                    for y in [0, height / 2, height] {
                        let spot = curl.place(SIMD2(0, y))
                        XCTAssertEqual(spot.x, 0, accuracy: 0.01); XCTAssertEqual(spot.y, y, accuracy: 0.01)
                    }
                }
            }
        }
    }

    func testAPageStartsFlatAndEndsOnTheOtherSide() {
        XCTAssertEqual(PageCurl(width: width, height: height, grab: 400, to: SIMD2(width - 0.01, 340)).place(SIMD2(width, height)).x, width, accuracy: 4, "A held edge lets go without a jump")
        let corner = SIMD2(width, height)
        XCTAssertEqual(PageCurl(width: width, height: height, grab: 700, to: SIMD2(width, 700)).place(corner), corner)
        XCTAssertEqual(PageCurl(width: width, height: height, grab: 700, to: SIMD2(-width, 700)).place(corner).x, -width, accuracy: 0.01)
    }
}
