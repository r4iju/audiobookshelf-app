import XCTest

@MainActor class NativeJourney: XCTestCase {
    override func tearDown() {
        XCUIApplication().terminate()
        super.tearDown()
    }

    /// iPad's native sidebar exposes destinations as cells; its toolbar may also contain a Search button.
    func mainDestination(_ name: String, in app: XCUIApplication) -> XCUIElement {
        let cell = app.cells.matching(NSPredicate(format: "label == %@", name)).firstMatch
        return cell.exists ? cell : app.buttons[name].firstMatch
    }

    /// Opens Library, and one library in it when named. The app starts on Home.
    func openLibrary(_ name: String? = nil, in app: XCUIApplication) {
        let tab = mainDestination("Library", in: app)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        // Tapping the tab again would scroll the library to its top.
        if !tab.isSelected { tab.tap() }
        guard let name else { return }
        let segment = app.segmentedControls.buttons[name], row = app.scrollViews["library-row"]
        XCTAssertTrue(segment.waitForExistence(timeout: 10) || row.exists)
        if segment.exists { segment.tap() } else { row.buttons[name].tap() }
    }

    /// iPad's bar moves the tools that do not fit into a menu of its own.
    func openLibraryTool(_ name: String, in app: XCUIApplication) {
        let tool = app.buttons[name].firstMatch, more = app.buttons["TopOverflowBarButtonItem"]
        XCTAssertTrue(tool.waitForExistence(timeout: 5) || more.exists)
        if !tool.exists { more.tap() }
        tool.tap()
    }

    func librarySearchField(_ app: XCUIApplication) -> XCUIElement {
        let field = app.searchFields["library-search"]
        return field.exists ? field : app.searchFields.firstMatch
    }

    /// Scrolls a form or a half-height sheet until the control can be tapped.
    @discardableResult func reveal(_ element: XCUIElement, in app: XCUIApplication) -> XCUIElement {
        for _ in 0..<8 where !(element.exists && element.isHittable) { app.swipeUp() }
        return element
    }

    /// A scrolled sheet folds its bar away together with Done.
    func closeSheet(_ app: XCUIApplication) {
        let done = app.buttons["Done"].firstMatch
        for _ in 0..<6 where !(done.exists && done.isHittable) { app.swipeDown() }
        done.tap()
    }

    /// The reader with its controls in view. They hide while pages turn, and touching the middle of the page brings them back.
    @discardableResult func readerControls(_ app: XCUIApplication) -> XCUIApplication {
        let close = app.buttons["Close reader"]
        if !close.waitForExistence(timeout: 1) { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)).tap(); _ = close.waitForExistence(timeout: 3) }
        return app
    }

    func openReaderTool(_ name: String, in app: XCUIApplication) {
        readerControls(app).buttons["reader-menu"].tap()
        app.buttons[name].firstMatch.tap()
    }

    func customizeReader(_ app: XCUIApplication) {
        openReaderTool("Themes & Settings", in: app)
        reveal(app.buttons["reader-customize"], in: app).tap()
    }

    func capture(_ name: String) {
        guard ProcessInfo.processInfo.environment["ABS_QA_CAPTURE_SCREENSHOTS"] == "1" else { return }
        let evidence = XCTAttachment(screenshot: XCUIApplication().screenshot())
        evidence.name = name
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    private func dismissConnectionKeyboard(_ app: XCUIApplication) {
        let hide = app.keyboards.buttons["Hide keyboard"].firstMatch
        if hide.exists { hide.tap() }
    }

    private func scrollConnectionForm(_ app: XCUIApplication) {
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        if form.exists { form.swipeUp() } else { app.swipeUp() }
    }

    /// Signs in and waits for Home, in any language.
    func connect(serverURL: String, arguments: [String] = []) {
        let app = XCUIApplication()
        app.launchArguments = ["--reset-preview-account"] + arguments
        app.launch()
        let server = app.textFields["server"]
        for _ in 0..<5 where !(server.exists && server.isHittable) { scrollConnectionForm(app) }
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        server.tap()
        server.typeText(serverURL)
        dismissConnectionKeyboard(app)
        let username = app.textFields["username"]
        for _ in 0..<3 where !(username.exists && username.isHittable) { scrollConnectionForm(app) }
        username.tap()
        username.typeText("qa")
        dismissConnectionKeyboard(app)
        let password = app.secureTextFields["password"]
        for _ in 0..<3 where !(password.exists && password.isHittable) { scrollConnectionForm(app) }
        password.tap()
        password.typeText("qa")
        dismissConnectionKeyboard(app)
        app.buttons["connect"].tap()
        XCTAssertTrue(app.scrollViews["home"].waitForExistence(timeout: 10), app.staticTexts["connection-error"].exists ? app.staticTexts["connection-error"].firstMatch.label : app.debugDescription)
    }

    func connectSelectAndRestore(serverURL: String, verifyRestoration: Bool = true, arguments: [String] = []) {
        connect(serverURL: serverURL, arguments: arguments)
        let app = XCUIApplication()
        openLibrary(in: app)
        guard verifyRestoration else { return }
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.navigationBars["Home"].waitForExistence(timeout: 10))
        openLibrary(in: app)
        XCTAssertFalse(app.secureTextFields["password"].exists)
    }

    func openPlayerSettings(_ app: XCUIApplication) {
        let open = app.buttons["Playback settings"]
        for _ in 0..<3 where !(open.exists && open.isHittable) { app.swipeUp() }
        open.tap()
    }

    /// Opens Playback settings, applies the switches in order and closes the panel.
    func playerSettings(_ app: XCUIApplication, _ switches: [(String, Bool)]) {
        openPlayerSettings(app)
        for (identifier, on) in switches {
            let toggle = app.switches[identifier]
            for _ in 0..<8 where !(toggle.exists && toggle.isHittable) { app.swipeUp() }
            XCTAssertTrue(toggle.waitForExistence(timeout: 3), "\(identifier) is missing from Playback settings")
            if (toggle.value as? String == "1") != on { toggle.switches.firstMatch.tap() }
            XCTAssertEqual(toggle.value as? String, on ? "1" : "0", identifier)
        }
        app.buttons["panel-done"].tap()
        waitForPanelToClose(app, "Settings")
        app.swipeDown(); app.swipeDown()
    }

    /// The whole-book position. iOS starts with the chapter track on, where playback-elapsed is the time within the
    /// chapter and the total track beside it shows the book. Both are divided by the playback speed unless that is turned off.
    func bookElapsed(_ app: XCUIApplication) -> XCUIElement { app.staticTexts["total-elapsed"] }
    /// Waits for a dismissed listening panel to leave the screen. On iPad the panel is a form sheet that is still
    /// animating out when the next tap arrives, and UIKit drops a tap made during that transition.
    func waitForPanelToClose(_ app: XCUIApplication, _ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.navigationBars[title])
        XCTAssertEqual(XCTWaiter().wait(for: [closed], timeout: 5), .completed, "The \(title) panel is still open", file: file, line: line)
    }


    struct ObservedRequest: Decodable {
        let method: String?
        let path: String
        let page: String?
        let ebookLocation: String?
        let applied: Bool?
        /// How many highlights and bookmarks the server had after it.
        let annotations: Int?
    }
    struct ProgressObservation: Decodable {
        let path: String
        let currentTime: Double
        let timeListened: Double
        let userId: String?
    }
    struct Observations: Decodable {
        let requests: [ObservedRequest]
        let reports: [ProgressObservation]
        let localSessions: [LocalSessionObservation]
        let readingProgress: [ReadingObservation]
    }
    struct ReadingObservation: Decodable {
        let libraryItemId: String
        let ebookLocation: String
        let ebookProgress: Double?
        let currentTime: Double?
    }
    struct LocalSessionObservation: Decodable {
        let id: String
        let currentTime: Double
        let timeListening: Double
    }
    func fixtureRequests() async throws -> [ObservedRequest] {
        try await fixtureObservations().requests
    }
    func fixtureObservations(server: String = "http://127.0.0.1:19765/abs") async throws -> Observations {
        let (data, response) = try await URLSession.shared.data(from: URL(string: server + "/__fixture__/observations")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try JSONDecoder().decode(Observations.self, from: data)
    }

}

enum FixtureControl {
    static func configure(_ mode: String) async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:19765/abs/__fixture__/configure")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["mode": mode])
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }
    /// Ends whatever the server was still handling, as a restart of the server does.
    static func restart() async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:19765/abs/__fixture__/restart")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }
}
