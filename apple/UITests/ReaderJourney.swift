import XCTest

@MainActor final class ReaderJourney: NativeJourney {
    func testEbookOnlyDetailsReadWithoutOfferingAnUnavailableListeningAction() async throws {
        try await FixtureControl.configure("pdf-ebook-only")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap()
        XCTAssertTrue(app.buttons["read-book"].waitForExistence(timeout: 5))
        let absent = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["play-book"])
        XCTAssertEqual(XCTWaiter().wait(for: [absent], timeout: 5), .completed, "Authoritative ebook-only details must not offer unavailable listening")
        app.buttons["read-book"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        app.buttons["Next page"].tap()
        XCTAssertTrue(app.staticTexts["Page 2 of 4"].waitForExistence(timeout: 5))
        readerControls(app).buttons["Close reader"].tap()
        XCTAssertTrue(app.buttons["read-book"].waitForExistence(timeout: 5))
    }

    func testDownloadedEPUBRemainsReadableWithUnreadableProgressStorage() async throws {
        try await downloadedReaderWithUnreadableStorage(mode: "epub-reader", content: "First passage by the window.")
    }
    func testDownloadedPDFRemainsReadableWithUnreadableProgressStorage() async throws {
        try await downloadedReaderWithUnreadableStorage(mode: "pdf-reader", content: "Page 1 of 4")
    }
    private func downloadedReaderWithUnreadableStorage(mode: String, content: String) async throws {
        try await FixtureControl.configure(mode)
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap()
        app.buttons[mode == "epub-reader" ? "Read EPUB" : "Read PDF"].tap()
        XCTAssertTrue(app.staticTexts[content].waitForExistence(timeout: 10))
        for _ in 0..<30 {
            if try await !fixtureObservations().readingProgress.isEmpty { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        let requestsBeforeRelaunch = try await fixtureRequests().filter { $0.method == "PATCH" && $0.path.contains("/progress/") }.count
        app.terminate(); app.launchArguments = ["--unreadable-preview-reading"]; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts[content].waitForExistence(timeout: 10), "A damaged reading journal must not prevent opening a valid downloaded book")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "could not be restored")).firstMatch.exists)
        let requestsAfterRelaunch = try await fixtureRequests().filter { $0.method == "PATCH" && $0.path.contains("/progress/") }.count
        XCTAssertEqual(requestsAfterRelaunch, requestsBeforeRelaunch)
    }
    func testUnreadableReadingStorageRemainsVisibleAcrossRelaunch() async throws {
        try await FixtureControl.configure("epub-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false, arguments: ["--unreadable-preview-reading"])
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 10))
        let failure = app.staticTexts["reading-save-error"]
        XCTAssertTrue(failure.waitForExistence(timeout: 3))
        guard failure.exists else { return }
        XCTAssertTrue(failure.label.contains("could not be restored"))
        app.buttons["Next page"].tap()
        let observations = try await fixtureObservations()
        XCTAssertTrue(observations.readingProgress.isEmpty, "Unreadable progress storage must not publish unsaved reading")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["reading-save-error"].waitForExistence(timeout: 10), "The original unreadable data must remain available for recovery")
    }
    func testEPUBVolumeNavigationPreferencesSurviveRelaunch() async throws {
        try await FixtureControl.configure("epub-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 10))
        customizeReader(app)
        let mode = app.buttons["reader-volume-mode"]
        reveal(mode, in: app)
        guard mode.exists else { return XCTFail("Reading settings must offer volume buttons") }
        mode.tap(); app.buttons["Mirrored"].tap()
        let listening = app.switches["Use volume buttons to navigate during playback"]
        reveal(listening, in: app).switches.firstMatch.tap(); XCTAssertEqual(listening.value as? String, "1")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 10))
        customizeReader(app)
        XCTAssertTrue(reveal(app.buttons["reader-volume-mode"], in: app).label.contains("Mirrored"))
        XCTAssertEqual(reveal(app.switches["Use volume buttons to navigate during playback"], in: app).value as? String, "1")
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
    func testRestoredEPUBPassagePublishesCorrectedPercentage() async throws {
        try await FixtureControl.configure("epub-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 10))
        openReaderTool("Contents", in: app); app.buttons["Second chapter"].tap()
        XCTAssertTrue(app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 10))
        for _ in 0..<30 {
            if (try await fixtureObservations().readingProgress.first?.ebookProgress ?? 0) > 0 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await FixtureControl.configure("epub-zero-percentage")
        app.terminate()
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 10))
        var fraction = 0.0
        for _ in 0..<30 {
            fraction = try await fixtureObservations().readingProgress.first?.ebookProgress ?? 0
            if fraction > 0 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertGreaterThan(fraction, 0, "Restoring the same CFI must correct its actual calculated reading percentage")
    }
    func testPlaceInALongChapterKeepsItsPercentageWhenReopened() async throws {
        try await FixtureControl.configure("epub-long")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 15))
        readerControls(app).sliders["reader-scrubber"].adjust(toNormalizedSliderPosition: 0.8)
        var jumped = 0.0
        for _ in 0..<50 {
            jumped = try await fixtureObservations().readingProgress.first?.ebookProgress ?? 0
            if jumped > 0.5 { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertGreaterThan(jumped, 0.6); XCTAssertLessThan(jumped, 0.95)
        app.terminate()
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        let scrubber = app.sliders["reader-scrubber"]
        XCTAssertTrue(scrubber.waitForExistence(timeout: 15))
        for _ in 0..<150 { if scrubber.isEnabled { break }; try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(scrubber.isEnabled, "The book must have opened")
        try await Task.sleep(nanoseconds: 3_000_000_000)
        XCTAssertEqual(Double(scrubber.normalizedSliderPosition), jumped, accuracy: 0.05, "The reopened book must show the saved place")
        let reopened = try await fixtureObservations().readingProgress.first?.ebookProgress ?? 0
        XCTAssertEqual(reopened, jumped, accuracy: 0.01)
    }
    func testEPUBPublisherStylesImagesAndSwipeNavigation() async throws {
        try await FixtureControl.configure("epub-styled")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Publisher hidden text"].exists, "Archived publisher CSS must apply to the rendered chapter")
        XCTAssertTrue(app.images["Illustration from the publisher"].exists)
        app.webViews["epub-document"].swipeLeft()
        var location = ""
        for _ in 0..<50 {
            location = try await fixtureObservations().readingProgress.first?.ebookLocation ?? ""
            if location.hasPrefix("epubcfi(/6/4") { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(location.hasPrefix("epubcfi(/6/4"), "Swiping must advance the actual rendered and published passage")
    }
    func testEPUBReadingWhileListeningRetainsAwakePreference() async throws {
        try await FixtureControl.configure("epub-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["play-book"].tap()
        XCTAssertTrue(app.buttons["mini-pause-playback"].waitForExistence(timeout: 10))
        app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 10))
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { value, _ in
            guard let element = value as? XCUIElement, let seconds = Int(element.label) else { return false }
            return seconds >= 10
        }, object: app.staticTexts["reader-audio-elapsed"])
        await fulfillment(of: [advanced], timeout: 10)
        app.buttons["reader-pause-playback"].tap()
        customizeReader(app)
        let awake = app.switches["Keep screen awake"]
        reveal(awake, in: app)
        guard awake.exists else { return XCTFail("Reading settings must offer to keep the screen awake") }
        awake.switches.firstMatch.tap(); XCTAssertEqual(awake.value as? String, "1")
        closeSheet(app)
        openReaderTool("Contents", in: app); app.buttons["Second chapter"].tap()
        XCTAssertTrue(app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 10))
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 10))
        customizeReader(app)
        XCTAssertEqual(reveal(app.switches["Keep screen awake"], in: app).value as? String, "1")
    }
    func testInvalidEPUBRecoveryOpensLongDocument() async throws {
        try await FixtureControl.configure("epub-invalid")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Read EPUB"].tap()
        XCTAssertTrue(app.buttons["Try again"].waitForExistence(timeout: 10))
        guard app.buttons["Try again"].exists else { print(app.debugDescription); return }
        try await FixtureControl.configure("epub-long")
        app.buttons["Try again"].tap()
        XCTAssertTrue(app.staticTexts["First passage by the window."].waitForExistence(timeout: 15))
        openReaderTool("Contents", in: app); app.buttons["Second chapter"].tap()
        XCTAssertTrue(app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 15))
        try await Task.sleep(nanoseconds: 500_000_000)
        let prior = try await fixtureObservations().readingProgress.first?.ebookLocation
        app.buttons["Next page"].tap()
        var current = prior
        for _ in 0..<50 {
            current = try await fixtureObservations().readingProgress.first?.ebookLocation
            if current != prior { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNotEqual(current, prior, "Page navigation must advance actual long-document content")
        capture("Native EPUB long document after page turn")
    }
    func testEPUBChapterLocationSurvivesDownloadedOfflineRelaunch() async throws {
        try await FixtureControl.configure("epub-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap()
        let read = app.buttons["Read EPUB"]
        XCTAssertTrue(read.waitForExistence(timeout: 3))
        guard read.exists else { return }
        read.tap()
        let first = app.staticTexts["First passage by the window."].waitForExistence(timeout: 10)
        XCTAssertTrue(first)
        guard first else { print(app.debugDescription); return }
        openReaderTool("Contents", in: app); app.buttons["Second chapter"].tap()
        XCTAssertTrue(app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 10))
        var location: String?
        for _ in 0..<30 {
            location = try await fixtureObservations().readingProgress.first?.ebookLocation
            if location?.hasPrefix("epubcfi(") == true { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(location?.hasPrefix("epubcfi(") == true, "EPUB progress must identify the actual passage")
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Second passage beneath the stars."].waitForExistence(timeout: 10))
    }
    func testSupplementaryPDFDownloadsAndRetainsItsOwnPage() async throws {
        try await FixtureControl.configure("pdf-remote")
        try await FixtureControl.configure("pdf-supplementary")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap()
        let read = app.buttons["Read Listening notes.pdf"]
        XCTAssertTrue(app.buttons["Read PDF"].waitForExistence(timeout: 3))
        reveal(read, in: app).tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 2"].waitForExistence(timeout: 10))
        app.buttons["Next page"].tap(); readerControls(app).buttons["Close reader"].tap()
        app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 4 of 4"].waitForExistence(timeout: 10), "Supplementary pages must not replace primary reading progress")
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Download Listening notes.pdf"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0-notes"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0-notes"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Page 2 of 2"].waitForExistence(timeout: 10))
        XCTAssertTrue((app.otherElements["pdf-document"].value as? String)?.contains("Listening notes - Passage 2") == true)
    }
    func testNewerPageSurvivesAnOlderPublicationInFlight() async throws {
        try await verifyNewerPageDuringPublication(mode: "pdf-delayed")
    }
    func testNewerPageSurvivesAnAppliedPublicationWithLostResponse() async throws {
        try await verifyNewerPageDuringPublication(mode: "pdf-lost-ack")
    }
    func testNewerPageSurvivesLostAcknowledgmentThenRejectedRetry() async throws {
        try await verifyNewerPageDuringPublication(mode: "pdf-double-failure")
    }
    private func verifyNewerPageDuringPublication(mode: String) async throws {
        try await FixtureControl.configure(mode)
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        let initialRequestCount = try await fixtureRequests().count
        app.buttons["Next page"].tap()
        var issued = false
        for _ in 0..<30 {
            issued = try await fixtureRequests().dropFirst(initialRequestCount).contains { $0.method == "PATCH" && $0.path == "/api/me/progress/book-0" && $0.ebookLocation == "2" }
            if issued { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(issued, "The older page must be in flight before advancing")
        guard issued else { return }
        app.buttons["Next page"].tap()
        XCTAssertTrue(app.staticTexts["Page 3 of 4"].waitForExistence(timeout: 5))
        if mode != "pdf-delayed" {
            // The older page reached the server with its answer lost and may still be applied, so the newer page
            // stays on this device until a restart asked for after it is confirmed.
            try await Task.sleep(nanoseconds: 3_000_000_000)
            let sent = try await fixtureRequests().dropFirst(initialRequestCount)
            XCTAssertFalse(sent.contains { $0.ebookLocation == "3" }, "The newer page was sent while the older one could still be applied")
            let applied = try await fixtureObservations().readingProgress.first?.ebookLocation
            XCTAssertEqual(applied, "2", "Precondition: the server applied the older page")
            readerControls(app).buttons["Close reader"].tap()
            let restart = app.buttons["restart-server"]
            for _ in 0..<6 where !restart.waitForExistence(timeout: 2) || !restart.isHittable { app.swipeUp() }
            XCTAssertTrue(restart.waitForExistence(timeout: 10), "Open details should offer a server restart once a save got no answer")
            restart.tap()
            let confirm = app.alerts.buttons["Server restarted"]
            XCTAssertTrue(confirm.waitForExistence(timeout: 10))
            try await FixtureControl.restart()
            confirm.tap()
            app.buttons["Read PDF"].tap()
            XCTAssertTrue(app.staticTexts["Page 3 of 4"].waitForExistence(timeout: 10))
        }
        if mode == "pdf-double-failure" {
            var rejected = false
            for _ in 0..<60 {
                rejected = try await fixtureRequests().dropFirst(initialRequestCount).contains { $0.ebookLocation == "3" && $0.applied == false }
                if rejected { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertTrue(rejected, "The newer page retry must be rejected before it reaches server progress")
            try await Task.sleep(nanoseconds: 500_000_000)
            readerControls(app).buttons["Close reader"].tap(); app.buttons["Read PDF"].tap()
            XCTAssertTrue(app.staticTexts["Page 3 of 4"].waitForExistence(timeout: 10))
        }
        var latest: String?
        for _ in 0..<50 {
            latest = try await fixtureObservations().readingProgress.first?.ebookLocation
            if latest == "3" { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(latest, "3", "An older publication's echo must not replace the newer local page")
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 3 of 4"].waitForExistence(timeout: 10))
    }
    func testPDFReadingKeepsAudioPlayingAndRetainsDisplayPreference() async throws {
        try await FixtureControl.configure("pdf-audio")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["play-book"].tap()
        XCTAssertTrue(app.buttons["mini-pause-playback"].waitForExistence(timeout: 10))
        app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["reader-pause-playback"].waitForExistence(timeout: 3), "Listening controls must remain reachable while reading")
        guard app.buttons["reader-pause-playback"].exists else { return }
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { value, _ in
            guard let element = value as? XCUIElement, let seconds = Int(element.label) else { return false }
            return seconds >= 10
        }, object: app.staticTexts["reader-audio-elapsed"])
        await fulfillment(of: [advanced], timeout: 10)
        app.buttons["Next page"].tap(); readerControls(app).buttons["reader-pause-playback"].tap()
        openReaderTool("Page actions", in: app)
        XCTAssertEqual(app.switches["Continuous"].value as? String, "0")
        app.switches["Continuous"].switches.firstMatch.tap()
        XCTAssertEqual(app.switches["Continuous"].value as? String, "1")
        capture("Native PDF continuous reading")
        app.buttons["Done"].tap()
        app.otherElements["pdf-document"].swipeUp(velocity: .slow)
        XCTAssertTrue(app.staticTexts["Page 3 of 4"].waitForExistence(timeout: 5))
        readerControls(app).buttons["Stop listening"].tap()
        XCTAssertTrue(app.buttons["Close reader"].exists)
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 3 of 4"].waitForExistence(timeout: 10))
        openReaderTool("Page actions", in: app)
        XCTAssertEqual(app.switches["Continuous"].value as? String, "1")
        app.buttons["Done"].tap()
        XCTAssertTrue((app.otherElements["pdf-document"].value as? String)?.contains("Passage 3") == true)
        let observed = try await fixtureObservations()
        XCTAssertTrue(observed.localSessions.contains { $0.timeListening > 0 && $0.currentTime >= 10 })
    }
    func testFirstOfflineOpeningUsesReadingPositionCapturedDuringDownload() async throws {
        try await FixtureControl.configure("pdf-remote")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Page 4 of 4"].waitForExistence(timeout: 10), "Download must retain server reading progress before the first offline opening")
    }
    func testReadingWaitsForPendingAudioAndPreservesBothPositionsOnReconnect() async throws {
        try await FixtureControl.configure("pdf-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["Play offline"].tap()
        app.buttons["mini-pause-playback"].tap(); app.buttons["mini-player"].tap()
        app.buttons["Forward 10 seconds"].tap()
        XCTAssertTrue(app.staticTexts["File 2 of 2"].waitForExistence(timeout: 5))
        let position = try XCTUnwrap(Int(app.staticTexts["playback-elapsed"].label.split(separator: " ").first ?? ""))
        app.buttons["Done"].tap()
        try await FixtureControl.configure("offline-progress")
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        app.buttons["Next page"].tap()
        XCTAssertTrue(app.staticTexts["Page 2 of 4"].waitForExistence(timeout: 5))
        let unpublished = try await fixtureObservations().readingProgress
        XCTAssertTrue(unpublished.isEmpty, "Page publication must wait for unsent audio, rather than advancing its shared timestamp")
        try await FixtureControl.configure("pdf-reader")
        readerControls(app).buttons["Close reader"].tap(); app.navigationBars.buttons["BackButton"].tap(); app.buttons["Done"].tap()
        app.buttons["mini-player"].tap(); app.buttons["Close playback"].tap()
        for _ in 0..<30 {
            if !(try await fixtureObservations().readingProgress).isEmpty { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let observed = try await fixtureObservations()
        let published = try XCTUnwrap(observed.readingProgress.first)
        XCTAssertEqual(published.ebookLocation, "2")
        XCTAssertGreaterThanOrEqual(published.currentTime ?? 0, Double(position))
        app.terminate(); app.launch()
        app.buttons["book-book-0"].tap(); app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 2 of 4"].waitForExistence(timeout: 10))
    }
    func testInvalidPDFRecoveryAndLongDocumentPageNavigation() async throws {
        try await FixtureControl.configure("pdf-invalid")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.buttons["Try again"].waitForExistence(timeout: 10))
        try await FixtureControl.configure("pdf-long")
        app.buttons["Try again"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 120"].waitForExistence(timeout: 10))
        openReaderTool("Page actions", in: app)
        let page = app.textFields["reader-page"]
        XCTAssertTrue(page.waitForExistence(timeout: 3), "Long documents need direct page navigation")
        guard page.exists else { return }
        page.tap(); page.typeText("119")
        app.buttons["Go to page"].tap()
        XCTAssertTrue(app.staticTexts["Page 119 of 120"].waitForExistence(timeout: 3))
        app.buttons["Next page"].tap()
        XCTAssertTrue(app.staticTexts["Page 120 of 120"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Next page"].isEnabled)
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 120 of 120"].waitForExistence(timeout: 10))
    }
    func testPDFPageRotationAndPositionSurviveDownloadedOfflineRelaunch() async throws {
        try await FixtureControl.configure("pdf-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap()
        let read = app.buttons["Read PDF"]
        XCTAssertTrue(read.waitForExistence(timeout: 3))
        guard read.exists else { return }
        read.tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.otherElements["pdf-document"].exists)
        app.buttons["Next page"].tap()
        XCTAssertTrue(app.staticTexts["Page 2 of 4"].waitForExistence(timeout: 3))
        openReaderTool("Page actions", in: app)
        app.buttons["Rotate page"].tap()
        XCTAssertTrue(app.staticTexts["Rotation 90°"].exists)
        app.buttons["Done"].tap()
        readerControls(app).buttons["Close reader"].tap()
        app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap()
        app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Page 2 of 4"].waitForExistence(timeout: 10))
        openReaderTool("Page actions", in: app)
        XCTAssertTrue(app.staticTexts["Rotation 90°"].exists)
        app.buttons["Done"].tap()
        app.terminate(); app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Page 2 of 4"].waitForExistence(timeout: 10))
    }
    func testNewerRemotePDFPageWinsAfterOfflineReconnection() async throws {
        try await FixtureControl.configure("pdf-reader")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        try await FixtureControl.configure("offline-library")
        app.terminate(); app.launchArguments = []; app.launch()
        app.buttons["Open downloads"].firstMatch.tap(); app.buttons["offline-book-0"].tap(); app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        app.buttons["Next page"].tap(); app.buttons["Next page"].tap()
        XCTAssertTrue(app.staticTexts["Page 3 of 4"].waitForExistence(timeout: 5))
        readerControls(app).buttons["Close reader"].tap(); app.terminate()
        try await FixtureControl.configure("pdf-remote")
        app.launch()
        XCTAssertTrue(app.buttons["book-book-0"].waitForExistence(timeout: 10))
        app.buttons["book-book-0"].tap(); app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 4 of 4"].waitForExistence(timeout: 10), "Newer reading on another client must survive reconnect")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Native PDF remote page"; screenshot.lifetime = .keepAlways; add(screenshot)
    }

    func testOriginalPDFOrientationAndEbookUpgradeRetainDownloadedAudio() async throws {
        try await FixtureControl.configure("baseline")
        connectSelectAndRestore(serverURL: "http://127.0.0.1:19765/abs", verifyRestoration: false)
        let app = XCUIApplication()
        app.buttons["book-book-0"].tap(); app.buttons["Download for offline"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        let originals = try await fixtureRequests().filter { $0.path.hasSuffix("/download") }.count
        app.buttons["Library"].tap()
        try await FixtureControl.configure("pdf-rotated")
        app.buttons["book-book-0"].tap()
        XCTAssertTrue(app.buttons["Read PDF"].waitForExistence(timeout: 3))
        app.buttons["Read PDF"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        openReaderTool("Page actions", in: app)
        XCTAssertTrue(app.staticTexts["Rotation 90°"].exists, "Document-authored page rotation must be preserved")
        app.buttons["Rotate page"].tap()
        XCTAssertTrue(app.staticTexts["Rotation 180°"].exists)
        app.buttons["Done"].tap()
        readerControls(app).buttons["Close reader"].tap(); app.buttons["Download PDF"].tap()
        app.navigationBars.buttons["BackButton"].tap(); app.buttons["Downloads"].tap()
        XCTAssertTrue(app.buttons["offline-book-0"].waitForExistence(timeout: 45))
        app.buttons["offline-book-0"].tap()
        XCTAssertTrue(app.buttons["read-downloaded-ebook"].waitForExistence(timeout: 5), "Existing audio downloads must be able to gain their ebook")
        guard app.buttons["read-downloaded-ebook"].exists else { return }
        app.buttons["read-downloaded-ebook"].tap()
        XCTAssertTrue(app.staticTexts["Page 1 of 4"].waitForExistence(timeout: 10))
        openReaderTool("Page actions", in: app)
        XCTAssertTrue(app.staticTexts["Rotation 180°"].exists)
        let files = try await fixtureRequests().filter { $0.path.hasSuffix("/download") }
        XCTAssertEqual(files.count, originals + 1, "Only the new ebook should download")
    }

}
