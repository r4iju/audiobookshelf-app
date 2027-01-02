import XCTest

@MainActor final class PreferencesJourney: NativeJourney {
    private func openUtility(_ title: String, in app: XCUIApplication) {
        app.buttons["Settings"].tap()
        let destination = app.buttons[title]
        for _ in 0..<4 where !(destination.exists && destination.isHittable) { app.swipeUp() }
        destination.tap()
    }

    func testReadingPreferencesStayConsistentBetweenSettingsAndTheReader() async throws {
        try await FixtureControl.configure("epub-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["Settings"].tap()
        let preferences = app.buttons["reading-settings"]
        XCTAssertTrue(preferences.waitForExistence(timeout: 5), "Reading preferences must be available before opening a book")
        guard preferences.exists else { return }
        preferences.tap()
        reveal(app.buttons["reader-volume-mode"], in: app).tap(); app.buttons["Mirrored"].tap()
        let awake = app.switches["Keep screen awake"]
        reveal(awake, in: app).switches.firstMatch.tap()
        let back = app.navigationBars.buttons.firstMatch
        for _ in 0..<3 where !(back.exists && back.isHittable) { app.swipeDown() }
        back.tap()
        app.buttons["Library"].tap(); app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 10))
        customizeReader(app)
        XCTAssertTrue(reveal(app.buttons["reader-volume-mode"], in: app).label.contains("Mirrored"))
        XCTAssertEqual(reveal(app.switches["Keep screen awake"], in: app).value as? String, "1")
        reveal(app.buttons["reader-volume-mode"], in: app).tap(); app.buttons["Off"].tap()
        closeSheet(app); readerControls(app).buttons["Close reader"].tap()
        app.buttons["Settings"].tap(); app.buttons["reading-settings"].tap()
        XCTAssertTrue(reveal(app.buttons["reader-volume-mode"], in: app).label.contains("Off"), "Settings must not overwrite the reader's latest preference")
        XCTAssertEqual(reveal(app.switches["Keep screen awake"], in: app).value as? String, "1")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Settings"].tap(); app.buttons["reading-settings"].tap()
        XCTAssertTrue(reveal(app.buttons["reader-volume-mode"], in: app).label.contains("Off"))
        XCTAssertEqual(reveal(app.switches["Keep screen awake"], in: app).value as? String, "1")
        capture("Reading preferences shared with reader")
    }
    func testPlaybackPreferencesCanBeChangedBeforeListeningAndSurviveRelaunch() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["Settings"].tap()
        let preferences = app.buttons["listening-settings"]
        XCTAssertTrue(preferences.waitForExistence(timeout: 5), "Playback preferences must be available without starting a listening session")
        guard preferences.exists else { return }
        preferences.tap()
        let total = app.switches["total-track-setting"]
        XCTAssertTrue(total.waitForExistence(timeout: 3))
        total.switches.firstMatch.tap()
        XCTAssertEqual(total.value as? String, "0")
        XCTAssertEqual(app.switches["chapter-track-setting"].value as? String, "1", "At least one progress track remains enabled")
        XCTAssertFalse(app.buttons["mini-player"].exists, "Editing preferences must not start listening")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Settings"].tap(); app.buttons["listening-settings"].tap()
        XCTAssertEqual(app.switches["total-track-setting"].value as? String, "0")
        XCTAssertEqual(app.switches["chapter-track-setting"].value as? String, "1")
        XCTAssertFalse(app.buttons["mini-player"].exists)
        capture("Playback preferences before listening")
    }
    func testLegacyImportOpensBeforeSigningIntoAServer() async throws {
        let app = XCUIApplication()
        app.launchArguments = ["--reset-preview-account"]
        app.launch()
        XCTAssertTrue(app.textFields["server"].waitForExistence(timeout: 8))
        app.swipeUp()
        let migration = app.buttons["Import previous app data"]
        XCTAssertTrue(migration.waitForExistence(timeout: 3))
        guard migration.exists else { return }
        migration.tap()
        XCTAssertTrue(app.buttons["Choose export"].waitForExistence(timeout: 3))
    }

    func testIncompleteExportShowsAnErrorAndCanBeChosenAgain() async throws {
        let app = XCUIApplication()
        app.launchArguments = ["--reset-preview-account"]
        app.launch()
        XCTAssertTrue(app.textFields["server"].waitForExistence(timeout: 8))
        app.swipeUp()
        app.buttons["Import previous app data"].tap()
        let choose = app.buttons["Choose export"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        choose.tap()
        let browse = app.buttons["Browse"]
        XCTAssertTrue(browse.waitForExistence(timeout: 5), "Choosing an export must present the native file picker")
        guard browse.exists else { return }
        browse.tap()
        let local = app.cells.containing(.staticText, identifier: "On My iPhone").firstMatch
        if local.waitForExistence(timeout: 5) { local.tap() }
        let folder = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "Bookshelf")).firstMatch
        if folder.exists { folder.tap() }
        let open = app.buttons["Open"]
        XCTAssertTrue(open.waitForExistence(timeout: 5), "The native picker must allow selecting the app's owned Documents folder")
        guard open.exists else { return }
        open.tap()
        let error = app.staticTexts["Choose the complete export package or the folder containing archive.json. An unfinished export cannot be imported."]
        XCTAssertTrue(error.waitForExistence(timeout: 8), "An incomplete export must show actionable feedback after the picker closes")
        capture("Incomplete export feedback")
        app.buttons["Choose export"].tap()
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 5), "Choosing another export must remain available after failure")
    }

    func testDismissingExportPickerAllowsChoosingAgain() async throws {
        let app = XCUIApplication()
        app.launchArguments = ["--reset-preview-account"]
        app.launch()
        XCTAssertTrue(app.textFields["server"].waitForExistence(timeout: 8))
        app.swipeUp()
        app.buttons["Import previous app data"].tap()
        let choose = app.buttons["Choose export"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        choose.tap()
        XCTAssertTrue(app.buttons["Browse"].waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.09))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        XCTAssertTrue(choose.waitForExistence(timeout: 5))
        choose.tap()
        XCTAssertTrue(app.buttons["Browse"].waitForExistence(timeout: 5), "Dismissing the native picker must release the selection so another export can be chosen")
        capture("Export picker reopened after dismissal")
    }

    func testLegacyImportExplainsExportAndReauthentication() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["Settings"].tap(); app.swipeUp()
        let migration = app.buttons["Import previous app data"]
        XCTAssertTrue(migration.waitForExistence(timeout: 3))
        guard migration.exists else { return }
        migration.tap()
        XCTAssertTrue(app.buttons["Choose export"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Sign in again after importing to access each account."].exists)
        XCTAssertTrue(app.staticTexts["Your previous app and its original files stay available."].exists)
        capture("Native legacy import")
    }

    func testSeparateStreamingAndDownloadNetworkChoicesPersist() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["Settings"].tap()
        app.swipeUp()
        let network = app.buttons["Network preferences"]
        XCTAssertTrue(network.waitForExistence(timeout: 3))
        guard network.exists else { return }
        network.tap()
        app.buttons["streaming-ask"].tap(); app.buttons["downloads-never"].tap()
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Settings"].tap(); app.swipeUp()
        app.buttons["Network preferences"].tap()
        XCTAssertEqual(app.buttons["streaming-ask"].value as? String, "Selected")
        XCTAssertEqual(app.buttons["downloads-never"].value as? String, "Selected")
        app.buttons["streaming-never"].tap(); app.buttons["downloads-always"].tap()
        app.terminate(); app.launch()
        app.buttons["Settings"].tap(); app.swipeUp()
        app.buttons["Network preferences"].tap()
        XCTAssertEqual(app.buttons["streaming-never"].value as? String, "Selected")
        XCTAssertEqual(app.buttons["downloads-always"].value as? String, "Selected")
        capture("Native network preferences")
    }
    func testYearReviewUsesServerCalendarWithBuddhistDeviceLocale() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false, arguments: ["-AppleLocale", "en_US@calendar=buddhist"])
        let app = XCUIApplication()
        openUtility("Statistics", in: app); app.buttons["Year in review"].tap()
        XCTAssertTrue(app.staticTexts["120 minutes listened"].waitForExistence(timeout: 8))
        let year = Calendar(identifier: .gregorian).component(.year, from: Date())
        let requests = try await fixtureRequests()
        XCTAssertTrue(requests.contains { $0.path == "/api/me/stats/year/\(year)" }, "Protocol years must remain Gregorian with another device calendar")
    }
    func testYearReviewShowsServerTotalsAndChangesYear() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        openUtility("Statistics", in: app)
        let review = app.buttons["Year in review"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        guard review.exists else { return }
        review.tap()
        XCTAssertTrue(app.staticTexts["120 minutes listened"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["5 books finished"].exists)
        XCTAssertTrue(app.staticTexts["9 books listened to"].exists)
        XCTAssertTrue(app.staticTexts["12 listening sessions"].exists)
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["Mira Vale"].exists)
        XCTAssertTrue(app.staticTexts["QA Narrator"].exists)
        capture("Native year in review")
        app.swipeDown(); app.buttons["Previous year"].tap()
        XCTAssertTrue(app.staticTexts["60 minutes listened"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["2 books finished"].exists)
        let year = Calendar.current.component(.year, from: Date())
        let requests = try await fixtureRequests()
        XCTAssertTrue(requests.contains { $0.path == "/api/me/stats/year/\(year)" })
        XCTAssertTrue(requests.contains { $0.path == "/api/me/stats/year/\(year - 1)" })
    }
    func testLiveBookProgressRequiresCompletionConfirmationWithoutLeavingDetails() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-1"].tap(); app.buttons["play-book"].tap()
        let elapsed = XCTNSPredicateExpectation(predicate: NSPredicate { element, _ in
            guard let button = element as? XCUIElement else { return false }
            return button.staticTexts.allElementsBoundByIndex.contains { label in
                label.label.contains(" of ") && (Int(label.label.split(separator: " ").first ?? "") ?? 0) > 0
            }
        }, object: app.buttons["mini-player"])
        await fulfillment(of: [elapsed], timeout: 8)
        app.buttons["Mark finished"].tap()
        XCTAssertTrue(app.alerts["Mark book finished?"].waitForExistence(timeout: 3), "Live progress must not bypass the saved-progress confirmation")
        if app.alerts["Mark book finished?"].exists { app.alerts["Mark book finished?"].buttons["Cancel"].tap() }
        XCTAssertTrue(app.buttons["mini-pause-playback"].exists, "Canceling completion must preserve listening")
    }
    func testFinishedBookLeavesNotFinishedFilterWhenReturningToCatalog() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        openLibraryTool("Filter library", in: app); app.buttons["Progress"].tap(); app.buttons["Not finished"].tap()
        XCTAssertTrue(app.buttons["book-book-0"].waitForExistence(timeout: 8))
        app.buttons["book-book-0"].tap(); app.buttons["Mark finished"].tap()
        app.alerts["Mark book finished?"].buttons["Mark finished"].tap()
        XCTAssertTrue(app.buttons["Mark unfinished"].waitForExistence(timeout: 8))
        app.navigationBars.buttons["BackButton"].tap()
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["book-book-0"])
        await fulfillment(of: [removed], timeout: 8)
        XCTAssertTrue(app.staticTexts["60"].exists, "The filtered total must reflect completion")
    }
    func testBookCompletionAfterListeningSurvivesRelaunchAndCanBeReversed() async throws {
        try await FixtureControl.configure("baseline")
        let changes = { (requests: [ObservedRequest]) in requests.filter { $0.method == "PATCH" && $0.path == "/api/me/progress/book-0" }.count }
        let earlier = changes(try await fixtureRequests())
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["play-book"].tap(); app.buttons["mini-player"].tap()
        XCTAssertTrue(app.buttons["pause-playback"].waitForExistence(timeout: 8))
        try await Task.sleep(nanoseconds: 2_000_000_000)
        app.navigationBars.buttons["Done"].tap()
        let finish = app.buttons["Mark finished"]
        XCTAssertTrue(finish.waitForExistence(timeout: 3))
        guard finish.exists else { return }
        finish.tap()
        XCTAssertTrue(app.alerts["Mark book finished?"].waitForExistence(timeout: 3))
        app.alerts["Mark book finished?"].buttons["Mark finished"].tap()
        XCTAssertTrue(app.buttons["Mark unfinished"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["mini-pause-playback"].exists, "Close matching listening before explicit completion")
        app.terminate(); app.launchArguments = []; app.launch()
        openLibrary(in: app)
        app.buttons["book-book-0"].tap()
        XCTAssertTrue(app.buttons["Mark unfinished"].waitForExistence(timeout: 8))
        app.buttons["Mark unfinished"].tap()
        XCTAssertTrue(app.buttons["Mark finished"].waitForExistence(timeout: 8))
        let now = changes(try await fixtureRequests())
        XCTAssertEqual(now - earlier, 2)
        app.terminate(); app.launch(); openLibrary(in: app); app.buttons["book-book-0"].tap()
        XCTAssertTrue(app.buttons["Mark finished"].waitForExistence(timeout: 8))
    }
    func testThemeAndHapticPreferencesPersistAndRemainAvailableAfterRelaunch() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        guard settings.exists else { return }
        settings.tap()
        app.buttons["appearance-settings"].tap()
        XCTAssertTrue(app.buttons["theme-black"].waitForExistence(timeout: 5))
        app.buttons["theme-black"].tap()
        app.buttons["haptic-off"].tap()
        XCTAssertEqual(app.buttons["theme-black"].value as? String, "Selected")
        XCTAssertEqual(app.buttons["haptic-off"].value as? String, "Selected")
        capture("Native black appearance settings")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Settings"].tap(); app.buttons["appearance-settings"].tap()
        XCTAssertTrue(app.buttons["theme-black"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["theme-black"].value as? String, "Selected")
        XCTAssertEqual(app.buttons["haptic-off"].value as? String, "Selected")
        app.buttons["theme-light"].tap(); app.buttons["haptic-heavy"].tap()
        capture("Native light appearance settings")
        app.terminate(); app.launch()
        app.buttons["Settings"].tap(); app.buttons["appearance-settings"].tap()
        XCTAssertTrue(app.buttons["theme-light"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["theme-light"].value as? String, "Selected")
        XCTAssertEqual(app.buttons["haptic-heavy"].value as? String, "Selected")
    }
    func testStatisticsShowServerListeningTotalsAndRecentSessions() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["Settings"].tap()
        let stats = app.buttons["Statistics"]
        for _ in 0..<4 where !(stats.exists && stats.isHittable) { app.swipeUp() }
        XCTAssertTrue(stats.waitForExistence(timeout: 3))
        guard stats.exists else { return }
        stats.tap()
        XCTAssertTrue(app.staticTexts["61 minutes listened"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["3 days listened"].exists)
        XCTAssertTrue(app.staticTexts["0 titles finished"].exists)
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["Stories for Tomorrow 03"].exists)
        let requests = try await fixtureRequests()
        XCTAssertTrue(requests.contains { $0.path == "/api/me/listening-stats" })
        capture("Native listening statistics")
    }
    func testChosenCatalogLayoutSurvivesRelaunchAndLibrarySwitch() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        XCTAssertTrue(app.buttons["Show list"].waitForExistence(timeout: 5))
        app.buttons["Show list"].tap()
        XCTAssertTrue(app.buttons["Show covers"].exists)
        app.terminate(); app.launchArguments = []; app.launch()
        openLibrary(in: app)
        XCTAssertTrue(app.buttons["Show covers"].waitForExistence(timeout: 10), "The chosen list presentation must survive relaunch")
        guard app.buttons["Show covers"].exists else { return }
        openLibrary("Podcasts", in: app)
        XCTAssertTrue(app.buttons["Show covers"].waitForExistence(timeout: 10), "The device display preference must also apply to another library")
        XCTAssertFalse(app.buttons["book-book-0"].exists, "The library behind must not be reachable")
        app.buttons["Show covers"].tap()
        app.terminate(); app.launch()
        openLibrary(in: app)
        XCTAssertTrue(app.buttons["Show list"].waitForExistence(timeout: 10))
    }
}
