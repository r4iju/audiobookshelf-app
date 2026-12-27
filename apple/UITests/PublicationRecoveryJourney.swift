import XCTest

/// A progress save a gateway gave up on, seen from open book details. Run through
/// `apple/scripts/verify-publication-recovery.sh`, which starts the fixture and passes its address.
@MainActor final class PublicationRecoveryJourney: NativeJourney {
    private var fixture: String!

    override func setUp() async throws {
        guard let address = ProcessInfo.processInfo.environment["ABS_PUBLICATION_FIXTURE"] else {
            throw XCTSkip("Needs the synthetic fixture started by verify-publication-recovery.sh")
        }
        fixture = address
        continueAfterFailure = false
        try await control("configure", ["mode": "held-sync"])
    }

    override func tearDown() async throws {
        try? await control("configure", ["mode": "baseline"])
    }

    private func control(_ name: String, _ body: [String: String] = [:]) async throws {
        var request = URLRequest(url: URL(string: fixture + "/__fixture__/" + name)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    private struct Restart: Decodable { let endedHandlers: Int }
    private struct Session: Decodable { let libraryItemId: String; let currentTime: Double; let timeListening: Double }
    private struct Request: Decodable { let method: String?; let path: String }
    private struct Report: Decodable { let path: String }
    private struct Observed: Decodable {
        let heldHandlers: Int
        let serverRestarts: [Restart]
        let localSessions: [Session]
        let requests: [Request]
        let reports: [Report]
        var book: [Session] { localSessions.filter { $0.libraryItemId == "book-0" } }
    }

    private func observed() async throws -> Observed {
        let (data, _) = try await URLSession.shared.data(from: URL(string: fixture + "/__fixture__/observations")!)
        return try JSONDecoder().decode(Observed.self, from: data)
    }

    /// A save a gateway gave up on does not hold back what is listened to after it, needs nothing from the owner,
    /// and leaves no listening lost or counted twice.
    func testListeningAfterASaveThatGotNoAnswerIsSentWithoutARestart() async throws {
        connectSelectAndRestore(serverURL: fixture, verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap()
        app.buttons["play-book"].tap()
        let pause = app.buttons["mini-pause-playback"], resume = app.buttons["mini-resume-playback"]
        XCTAssertTrue(pause.waitForExistence(timeout: 15))
        sleep(3)
        pause.tap()
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        var held = 0
        for _ in 0..<30 where held == 0 {
            try await Task.sleep(nanoseconds: 500_000_000)
            held = try await observed().heldHandlers
        }
        XCTAssertEqual(held, 1, "Precondition: the fixture held the save sent on pause")

        resume.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        sleep(3)
        pause.tap()
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        func listened(_ observed: Observed) -> Double { observed.book.reduce(0) { $0 + $1.timeListening } }
        var seen = try await observed()
        for _ in 0..<30 where listened(seen) <= 4 {
            try await Task.sleep(nanoseconds: 500_000_000)
            seen = try await observed()
        }
        XCTAssertGreaterThan(listened(seen), 4, "Listening from both plays reaches the server")
        XCTAssertEqual(seen.serverRestarts.count, 0)
        XCTAssertEqual(seen.heldHandlers, 1, "Precondition: the first save is still unanswered")
        for _ in 0..<4 { app.swipeUp() }
        XCTAssertFalse(app.buttons["restart-server"].exists, "Nothing is held back, so no restart is asked for")
        capture("Details after listening was sent")

        // Nothing is sent again after a relaunch.
        try await Task.sleep(nanoseconds: 2_000_000_000)
        seen = try await observed()
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.staticTexts["Audiobooks"].firstMatch.waitForExistence(timeout: 10))
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let after = try await observed()
        XCTAssertEqual(after.reports.count, seen.reports.count, "A delivered save must not be sent again")
        XCTAssertEqual(listened(after), listened(seen), accuracy: 0.01)
    }
}
