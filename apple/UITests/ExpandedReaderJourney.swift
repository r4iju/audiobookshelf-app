import XCTest

@MainActor final class ExpandedReaderJourney: NativeJourney {
    func testUnknownPDFLocationStaysIntactUntilReaderNavigates() async throws {
        try await FixtureControl.configure("pdf-unknown")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        XCTAssertTrue(app.buttons["book-book-0"].waitForExistence(timeout: 10))
        app.buttons["book-book-0"].tap(); app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["reading-location-warning"].exists)
        let observed = try await fixtureObservations()
        XCTAssertTrue(observed.readingProgress.isEmpty)
        app.buttons["Next page"].tap()
        XCTAssertTrue(app.staticTexts["Page 2 of 4"].waitForExistence(timeout: 5))
    }
    func testUnknownEPUBLocationStaysIntactUntilReaderNavigates() async throws {
        try await FixtureControl.configure("epub-unknown")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        XCTAssertTrue(app.buttons["book-book-0"].waitForExistence(timeout: 10))
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["reading-location-warning"].exists)
        let observed = try await fixtureObservations()
        XCTAssertTrue(observed.readingProgress.isEmpty, "Opening must not replace an unknown location")
        openReaderTool("Contents", in: app); app.buttons["Second chapter"].tap()
        let resumed = app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 10)
        capture("unknown-epub-after-navigation")
        XCTAssertTrue(resumed, app.debugDescription)
    }
    func testHighlightsNotesAndBookmarksFollowTheAccount() async throws {
        try await FixtureControl.configure("epub-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication(), passage = app.staticTexts["First passage by the window."], rows = app.descendants(matching: .any).matching(identifier: "reader-mark")
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(passage.waitForExistence(timeout: 10))
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: passage.frame.midX, dy: passage.frame.midY)).press(forDuration: 1)
        let add = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Add note")).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5), "Selected text must offer a note")
        add.tap()
        let note = app.textViews["highlight-note"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.typeText("Read this again"); app.buttons["Done"].firstMatch.tap()
        readerControls(app).buttons["reader-bookmark"].tap()
        XCTAssertTrue(app.buttons["Remove bookmark"].waitForExistence(timeout: 5))
        try await serverKeeps(2)

        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(passage.waitForExistence(timeout: 10))
        openReaderTool("Contents", in: app); app.buttons["Second chapter"].tap()
        XCTAssertTrue(app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 10))
        XCTAssertEqual(readerControls(app).buttons["reader-bookmark"].label, "Bookmark this page")
        openReaderTool("Bookmarks & Highlights", in: app)
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 5), "A device that signs in must get what was marked on another")
        let noted = rows.matching(NSPredicate(format: "label CONTAINS %@", "Read this again")).firstMatch
        XCTAssertTrue(noted.exists)
        noted.tap()
        XCTAssertTrue(passage.waitForExistence(timeout: 5), "A mark must lead to its passage")

        readerControls(app).buttons["reader-bookmark"].tap()
        XCTAssertTrue(app.buttons["Bookmark this page"].waitForExistence(timeout: 5))
        openReaderTool("Bookmarks & Highlights", in: app)
        noted.swipeLeft(); app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Nothing marked yet"].waitForExistence(timeout: 5))
        try await serverKeeps(0)
    }
    private func serverKeeps(_ count: Int) async throws {
        var kept: Int?
        for _ in 0..<80 {
            kept = try await fixtureRequests().last { $0.annotations != nil }?.annotations
            if kept == count { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(kept, count, "The server must keep what was marked")
    }

    func testCBZPagesResumeOffline() async throws { try await comic("cbz") }
    func testCBRPagesResumeOffline() async throws { try await comic("cbr") }
    func testMOBIPassageAndTypographyResumeOffline() async throws { try await textBook("mobi") }
    func testAZW3PassageAndTypographyResumeOffline() async throws { try await textBook("azw3") }
    private func textBook(_ format: String) async throws {
        try await FixtureControl.configure(format + "-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        XCTAssertTrue(app.buttons["book-book-0"].waitForExistence(timeout: 10))
        app.buttons["book-book-0"].tap()
        let read = app.buttons["Read " + format.uppercased()]
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        guard read.exists else { return }
        read.tap()
        XCTAssertTrue(app.staticTexts["Field chapter 1"].firstMatch.waitForExistence(timeout: 15))
        openReaderTool("Contents", in: app); app.buttons["Field chapter 3"].tap()
        XCTAssertTrue(app.staticTexts["Field chapter 3"].firstMatch.waitForExistence(timeout: 10))
        openReaderTool("Themes & Settings", in: app)
        reveal(app.buttons["reader-theme-paper"], in: app).tap(); closeSheet(app)
        capture(format + "-third-chapter")
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Field chapter 3"].firstMatch.waitForExistence(timeout: 15), "The authored passage must return offline after relaunch")
        openReaderTool("Themes & Settings", in: app)
        XCTAssertTrue(reveal(app.buttons["reader-theme-paper"], in: app).isSelected)
    }
    private func comic(_ format: String) async throws {
        try await FixtureControl.configure(format + "-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        XCTAssertTrue(app.buttons["book-book-0"].waitForExistence(timeout: 10))
        app.buttons["book-book-0"].tap()
        let read = app.buttons["Read " + format.uppercased()]
        XCTAssertTrue(read.waitForExistence(timeout: 5), "The primary comic must be available to read")
        guard read.exists else { return }
        read.tap()
        XCTAssertTrue(app.images["Panel 1.png"].waitForExistence(timeout: 15), "A decoded panel must be presented")
        app.buttons["Next page"].tap()
        XCTAssertTrue(app.images["Panel 2.png"].waitForExistence(timeout: 5), "Page numbers must sort numerically")
        openReaderTool("Contents", in: app); app.buttons["Panel 10.png"].tap()
        XCTAssertTrue(app.images["Panel 10.png"].waitForExistence(timeout: 5))
        capture(format + "-third-panel")
        readerControls(app).buttons["Close reader"].tap()
        app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.images["Panel 10.png"].waitForExistence(timeout: 15), "The actual saved panel must reopen offline after relaunch")
    }
}
