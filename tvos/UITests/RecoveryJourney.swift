import XCTest

/// Story #28: unsent listening survives termination and is reported exactly once.
final class RecoveryJourney: TVJourney {
    func testUnsentListeningSurvivesTerminationAndSyncsOnRelaunch() async throws {
        try await Fixture.configure("offline-progress")
        signIn()
        waitForHome()
        select(app.buttons["continue-listening.book-0"])
        select(app.buttons["play-item"])
        wait(app.staticTexts["playback-status"], label: "Playing", timeout: 20)
        sleep(4)
        remote.press(.playPause)
        wait(app.staticTexts["playback-status"], label: "Paused")
        XCTAssertTrue(app.staticTexts["playback-error"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["retry-sync"].exists, "A progress failure offers to save again")
        XCTAssertFalse(app.buttons["restart-playback"].exists)
        let listenedTo = seconds("now-playing-elapsed")
        XCTAssertGreaterThan(listenedTo, 6)
        app.terminate()
        try await Fixture.configure("baseline")
        let cleared = try await observations().localSessions
        XCTAssertTrue(cleared.isEmpty)

        launch(reset: false)
        waitForHome()
        var sessions: [Fixture.LocalSession] = []
        for _ in 0..<30 where sessions.isEmpty {
            try await Task.sleep(nanoseconds: 500_000_000)
            sessions = try await observations().localSessions
        }
        let recovered = try XCTUnwrap(sessions.first { $0.libraryItemId == "book-0" }, "Relaunch should send the saved listening")
        XCTAssertGreaterThanOrEqual(Int(recovered.currentTime), listenedTo - 1)
        XCTAssertGreaterThan(recovered.timeListening, 2)
        select(app.buttons["continue-listening.book-0"])
        XCTAssertTrue(app.staticTexts["detail-progress"].waitForExistence(timeout: 10))
        XCTAssertNotEqual(label("detail-progress"), "0:06 of 0:20 listened")

        let reported = try await observations().reports.count
        app.terminate()
        launch(reset: false)
        waitForHome()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let after = try await observations()
        XCTAssertEqual(after.reports.count, reported, "A delivered report must not be sent again")
        XCTAssertEqual(after.localSessions.filter { $0.libraryItemId == "book-0" }.map(\.timeListening).reduce(0, +), recovered.timeListening, accuracy: 0.01)
    }

    /// Story 14 on the TV: a login the server revoked is signed in again on a form the remote can read and reach
    /// whole, for the same account and server; Back leaves the book paused, and the listening held meanwhile is
    /// sent once the account signs in again, without playing by itself.
    func testSigningInAgainShowsTheWholeFormAndSendsTheHeldListeningWithoutPlaying() async throws {
        launch(reset: true)
        assertSignInFormFits("First sign-in")
        enter(TVJourney.fixture, into: app.textFields["serverURL"])
        enter("qa", into: app.textFields["username"])
        enter("qa", into: app.secureTextFields["password"])
        select(app.buttons["connect"])
        waitForHome()
        select(app.buttons["continue-listening.book-0"])
        select(app.buttons["play-item"])
        wait(app.staticTexts["playback-status"], label: "Playing", timeout: 20)
        sleep(2)
        try await Fixture.revoke("qa")
        let revoked = try await observations().reports.count
        remote.press(.playPause)
        wait(app.staticTexts["playback-status"], label: "Paused")
        let alert = app.alerts["Sign in again"].firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "Pausing for a revoked login did not ask to sign in again")
        let stoppedAt = seconds("now-playing-elapsed")
        select(alert.buttons["Sign in"].firstMatch)

        let password = app.secureTextFields["password"]
        XCTAssertTrue(password.waitForExistence(timeout: 10))
        capture("Signing in again")
        assertSignInFormFits("Signing in again")
        XCTAssertEqual(app.textFields["serverURL"].value as? String, TVJourney.fixture)
        XCTAssertEqual(app.textFields["username"].value as? String, "qa")
        XCTAssertFalse(app.textFields["serverURL"].isEnabled)
        XCTAssertFalse(app.textFields["username"].isEnabled)
        focus(password)
        focus(app.buttons["connect"])
        focus(app.buttons["sign-in-diagnostics"])

        // Back closes sign-in and keeps the book paused where it stopped, its listening still held on the TV.
        remote.press(.menu)
        XCTAssertTrue(password.waitForNonExistence(timeout: 5), "Back did not close signing in again")
        wait(app.staticTexts["playback-status"], label: "Paused")
        sleep(2)
        XCTAssertEqual(seconds("now-playing-elapsed"), stoppedAt)
        let held = try await observations().reports.count
        XCTAssertEqual(held, revoked, "A revoked login's listening reached the server")

        select(app.buttons.matching(NSPredicate(format: "label == %@", "Sign in again")).firstMatch)
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        select(alert.buttons["Sign in"].firstMatch)
        enter("qa", into: password)
        let beforeSignIn = try await observations().requests.count
        select(app.buttons["connect"])
        XCTAssertTrue(password.waitForNonExistence(timeout: 15), "Signing in again did not close sign-in")

        var delivered: Fixture.Report?
        for _ in 0..<40 where delivered == nil {
            delivered = try await observations().reports.dropFirst(held).last { $0.path == "/api/session/local-all" && $0.userId == "00000000-0000-4000-8000-000000000001" }
            if delivered == nil { try await Task.sleep(nanoseconds: 250_000_000) }
        }
        let report = try XCTUnwrap(delivered, "The held listening was not sent after signing in again")
        XCTAssertEqual(report.currentTime, Double(stoppedAt), accuracy: 1)
        sleep(3)
        XCTAssertEqual(label("playback-status"), "Paused", "Audio started by itself after signing in again")
        XCTAssertEqual(seconds("now-playing-elapsed"), stoppedAt)
        let afterSignIn = try await observations().requests.dropFirst(beforeSignIn)
        XCTAssertFalse(afterSignIn.contains { $0.path.hasPrefix("/audio/") }, "Audio loaded again after signing in")
        capture("Signed in again")
    }

    func testMediaFailureOffersRestartRatherThanSavingProgress() async throws {
        try await Fixture.configure("broken-audio")
        signIn()
        waitForHome()
        select(app.buttons["continue-listening.book-0"])
        select(app.buttons["play-item"])
        let restart = app.buttons["restart-playback"]
        XCTAssertTrue(restart.waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(app.staticTexts["playback-error"].exists)
        XCTAssertFalse(app.buttons["retry-sync"].exists, "Saving progress again cannot fix unplayable audio")
        try await Fixture.configure("baseline")
        select(restart)
        wait(app.staticTexts["playback-status"], label: "Playing", timeout: 30)
        XCTAssertEqual(label("now-playing-title"), "Stories for Tomorrow 01")
        XCTAssertFalse(app.staticTexts["playback-error"].exists)
    }

    /// A save a gateway gave up on does not hold back what is listened to after it, and needs nothing from the owner.
    func testLaterListeningIsSentAfterASaveThatGotNoAnswer() async throws {
        try await Fixture.configure("held-sync")
        signIn()
        waitForHome()
        select(app.buttons["continue-listening.book-0"])
        select(app.buttons["play-item"])
        wait(app.staticTexts["playback-status"], label: "Playing", timeout: 20)
        sleep(3)
        remote.press(.playPause)
        wait(app.staticTexts["playback-status"], label: "Paused")
        var held = 0
        for _ in 0..<30 where held == 0 {
            try await Task.sleep(nanoseconds: 500_000_000)
            held = try await observations().heldHandlers
        }
        XCTAssertEqual(held, 1, "Precondition: the first save was held by the fixture")

        remote.press(.playPause)
        wait(app.staticTexts["playback-status"], label: "Playing")
        sleep(3)
        remote.press(.playPause)
        wait(app.staticTexts["playback-status"], label: "Paused")
        let listenedTo = seconds("now-playing-elapsed")
        func sessions() async throws -> [Fixture.LocalSession] { try await observations().localSessions.filter { $0.libraryItemId == "book-0" } }
        var sent = try await sessions()
        for _ in 0..<30 where sent.map(\.timeListening).reduce(0, +) <= 4 {
            try await Task.sleep(nanoseconds: 500_000_000)
            sent = try await sessions()
        }
        XCTAssertGreaterThan(sent.map(\.timeListening).reduce(0, +), 4, "Listening from both plays reaches the server")
        XCTAssertGreaterThanOrEqual(Int(sent.map(\.currentTime).max() ?? 0), listenedTo - 1)
        XCTAssertFalse(app.staticTexts["now-playing-saves-waiting"].exists)

        tab("Settings")
        XCTAssertTrue(app.buttons["send-listening"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["publications-waiting"].exists, "Nothing is held back, so no restart is asked for")
    }
}
