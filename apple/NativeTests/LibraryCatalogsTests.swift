import XCTest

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
                ["id": "4", "libraryItemId": "unheard", "ebookLocation": "2", "ebookProgress": 0.4, "currentTime": 0, "duration": 20, "lastUpdate": 50],
            ]])
        }
        serve("ebooks", items: ["novel", "essay"], shelves: ["continue-reading": ["novel"], "recently-added": ["essay"]])
        serve("audiobooks", items: ["story", "both", "unheard"], shelves: ["continue-listening": ["both", "unheard", "story"], "continue-reading": ["unheard"], "recently-added": ["story"]])
        catalogs = LibraryCatalogs(api: APIClient(store: credentials, session: server.session()), libraries: [library("ebooks"), library("audiobooks")])
        home = HomeShelves(catalogs)
    }

    func testHomeContinuesEveryLibraryLatestFirstWithOneCardForEachTitle() async {
        await catalogs.open()
        XCTAssertEqual(home.continuing.map(\.item.id), ["story", "novel", "both", "unheard"])
        XCTAssertEqual(home.continuing.map(\.listening), [true, false, true, false], "A book that was only read is not one being listened to")
        XCTAssertEqual(home.continuing.map(\.reading), [false, true, true, true])
    }

    func testAFilterInOneLibraryLeavesHomeAndTheOtherLibraryAlone() async throws {
        serve("audiobooks", items: ["story"], shelves: [:])
        await catalogs.open()
        let audiobooks = try XCTUnwrap(catalogs.all.last)
        server.route("GET", "/abs/api/libraries/audiobooks/items") { _ in .status(400) }
        await audiobooks.changeFilter("issues")
        guard case .failed = audiobooks.state else { return XCTFail("The filter should be refused") }
        XCTAssertEqual(home.newest(in: audiobooks).entries.map(\.item.id), ["story"])
        XCTAssertNil(audiobooks.shelvesError)
        XCTAssertNil(catalogs.all.first?.filter)
    }

    func testALibraryThatFailsDoesNotHoldBackTheOthers() async {
        server.route("GET", "/abs/api/libraries/ebooks/personalized") { _ in .status(503) }
        await catalogs.open()
        XCTAssertTrue(home.ready)
        XCTAssertEqual(home.continuing.map(\.item.id), ["story", "both", "unheard"])
        XCTAssertNotNil(catalogs.all.first?.shelvesError)
    }

    func testLibrariesThatStayKeepWhatTheyLoadedWhenTheListChanges() async {
        await catalogs.open()
        catalogs.browse("audiobooks")
        let audiobooks = catalogs.browsed
        await audiobooks?.open()
        catalogs.update([library("audiobooks"), library("podcasts")])
        XCTAssertTrue(catalogs.browsed === audiobooks)
        XCTAssertNotNil(audiobooks?.shelves)
        guard case .content(let content) = audiobooks?.state else { return XCTFail("The library was emptied") }
        XCTAssertEqual(content.items.map(\.id), ["story", "both", "unheard"])
        catalogs.update([library("podcasts")])
        XCTAssertEqual(catalogs.browsed?.id, "podcasts", "A library that is gone gives way to one that is there")
        catalogs.update([library("audiobooks")])
        await catalogs.open()
        XCTAssertEqual(home.continuing.map(\.item.id), ["story", "both", "unheard"], "A library that comes back is asked again")
    }

    private func library(_ id: String) -> Library { Library(id: id, name: id, mediaType: "book", folders: nil) }

    private func serve(_ library: String, items: [String], shelves: [String: [String]]) {
        func item(_ id: String) -> [String: Any] { ["id": id, "libraryId": library, "mediaType": "book", "media": ["metadata": ["title": id]]] }
        server.route("GET", "/abs/api/libraries/\(library)/items") { _ in .json(200, ["results": items.map(item), "total": items.count]) }
        server.route("GET", "/abs/api/libraries/\(library)/personalized") { _ in .json(200, shelves.map { ["id": $0.key, "type": "book", "entities": $0.value.map(item)] as [String: Any] }) }
    }
}
