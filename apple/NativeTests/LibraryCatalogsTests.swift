import XCTest

/// Home gathers what several libraries hold, while each library keeps its own order, filter and place.
@MainActor final class LibraryCatalogsTests: XCTestCase {
    private let server = StubServer()
    private let credentials = MemoryCredentials()
    private var catalogs: LibraryCatalogs!
    private var home: HomeShelves!

    override func setUp() async throws {
        credentials.value = Credentials(server: "https://books.example.test/abs", accessToken: "token", refreshToken: nil, userID: "reader", username: "reader")
        server.route("GET", "/abs/api/me") { _ in
            .json(200, ["id": "reader", "username": "reader", "type": "user", "permissions": [String: Any](), "bookmarks": [Any](), "mediaProgress": [
                ["id": "1", "libraryItemId": "novel", "ebookLocation": "4", "ebookProgress": 0.23, "currentTime": 0, "lastUpdate": 200],
                ["id": "2", "libraryItemId": "story", "currentTime": 10, "duration": 20, "progress": 0.5, "lastUpdate": 300],
                ["id": "3", "libraryItemId": "both", "ebookLocation": "2", "ebookProgress": 0.1, "currentTime": 5, "duration": 20, "progress": 0.25, "lastUpdate": 100],
            ]])
        }
        serve("ebooks", items: ["novel", "essay"], shelves: ["continue-reading": ["novel"], "recently-added": ["essay"]])
        serve("audiobooks", items: ["story", "both"], shelves: ["continue-listening": ["both", "story"], "continue-reading": ["both"], "recently-added": ["story"]])
        catalogs = LibraryCatalogs(api: APIClient(store: credentials, session: server.session()), libraries: [library("ebooks"), library("audiobooks")])
        home = HomeShelves(catalogs)
    }

    func testHomeContinuesEveryLibraryLatestFirstWithOneCardForEachTitle() async {
        await catalogs.open()
        XCTAssertEqual(home.continuing.map(\.item.id), ["story", "novel", "both"])
        XCTAssertEqual(home.continuing.map(\.listening), [true, false, true])
        XCTAssertEqual(home.continuing.map(\.reading), [false, true, true])
    }

    func testAFilterInOneLibraryLeavesHomeAndTheOtherLibraryAlone() async throws {
        await catalogs.open()
        let audiobooks = try XCTUnwrap(catalogs.all.last)
        server.route("GET", "/abs/api/libraries/audiobooks/items") { _ in .json(200, ["results": [Any](), "total": 0]) }
        await audiobooks.changeFilter("genres.Tm9uZQ==")
        XCTAssertEqual(home.continuing.map(\.item.id), ["story", "novel", "both"])
        XCTAssertFalse(home.isEmpty, "A filter without results does not make the account look empty")
        XCTAssertNil(catalogs.all.first?.filter)
    }

    func testALibraryThatFailsDoesNotHoldBackTheOthers() async {
        server.route("GET", "/abs/api/libraries/ebooks/items") { _ in .status(503) }
        await catalogs.open()
        XCTAssertTrue(home.ready)
        XCTAssertEqual(home.continuing.map(\.item.id), ["story", "both"])
    }

    func testLibrariesThatStayKeepWhatTheyLoadedWhenTheListChanges() async {
        await catalogs.open()
        catalogs.browse("audiobooks")
        let audiobooks = catalogs.browsed
        catalogs.update([library("audiobooks"), library("podcasts")])
        XCTAssertTrue(catalogs.browsed === audiobooks)
        XCTAssertEqual(catalogs.browsed?.latest?.items.count, 2)
        catalogs.update([library("podcasts")])
        XCTAssertEqual(catalogs.browsed?.id, "podcasts", "A library that is gone gives way to one that is there")
    }

    private func library(_ id: String) -> Library { Library(id: id, name: id, mediaType: "book", folders: nil) }

    private func serve(_ library: String, items: [String], shelves: [String: [String]]) {
        func item(_ id: String) -> [String: Any] { ["id": id, "libraryId": library, "mediaType": "book", "media": ["metadata": ["title": id]]] }
        server.route("GET", "/abs/api/libraries/\(library)/items") { _ in .json(200, ["results": items.map(item), "total": items.count]) }
        server.route("GET", "/abs/api/libraries/\(library)/personalized") { _ in .json(200, shelves.map { ["id": $0.key, "type": "book", "entities": $0.value.map(item)] as [String: Any] }) }
    }
}
