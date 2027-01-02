import XCTest

/// An account with a library of ebooks and one of audiobooks.
@MainActor final class LibrariesJourney: NativeJourney {
    override func tearDown() async throws {
        try await FixtureControl.configure("baseline")
        try await super.tearDown()
    }

    func testEbooksAndAudiobooksMeetOnHomeAndKeepTheirPlacesInLibrary() async throws {
        try await FixtureControl.configure("ebook-library")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        mainDestination("Home", in: app).tap()
        XCTAssertTrue(app.buttons["continue-ebook-0"].waitForExistence(timeout: 10), "Home offers the ebook being read")
        XCTAssertTrue(app.buttons["continue-book-0"].exists, "Home offers the audiobook being listened to")

        openLibrary("Ebooks", in: app)
        XCTAssertTrue(app.buttons["book-ebook-0"].waitForExistence(timeout: 10))
        let farther = app.buttons["book-ebook-30"]
        for _ in 0..<12 where !(farther.exists && farther.isHittable) { app.swipeUp() }
        XCTAssertTrue(farther.isHittable)
        openLibrary("Audiobooks", in: app)
        XCTAssertTrue(app.buttons["book-book-0"].waitForExistence(timeout: 10))
        XCTAssertFalse(farther.exists && farther.isHittable)
        openLibrary("Ebooks", in: app)
        XCTAssertTrue(farther.waitForExistence(timeout: 5) && farther.isHittable, "Ebooks return to the place they were left at")

        mainDestination("Search", in: app).tap()
        let query = librarySearchField(app)
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.typeText("Tomorrow 01\n")
        XCTAssertTrue(app.buttons["search-ebook-0"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["search-book-0"].waitForExistence(timeout: 10), "Search covers every library")
    }

    func testALibraryThatCannotLoadLeavesTheOtherUsable() async throws {
        try await FixtureControl.configure("ebook-library-outage")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        mainDestination("Home", in: app).tap()
        XCTAssertTrue(app.buttons["continue-book-0"].waitForExistence(timeout: 10))
        openLibrary("Audiobooks", in: app)
        XCTAssertTrue(app.buttons["book-book-0"].waitForExistence(timeout: 10))
    }
}
