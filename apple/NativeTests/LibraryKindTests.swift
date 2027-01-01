import XCTest

@MainActor final class LibraryKindTests: XCTestCase {
    func testAnotherServersEbookLibraryIsLearnedOnceAllOfItIsKnown() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "library-kinds")); defaults.removePersistentDomain(forName: "library-kinds")
        let library: Library = try decode(["id": "l", "name": "Shelf", "mediaType": "book"])
        let ebook: LibraryItem = try decode(["id": "e", "mediaType": "book", "media": ["metadata": ["title": "Read"], "ebookFormat": "epub", "numTracks": 0]])
        let audio: LibraryItem = try decode(["id": "a", "mediaType": "book", "media": ["metadata": ["title": "Heard"], "numTracks": 1, "duration": 60]])
        let kinds = LibraryKinds(defaults: defaults)
        XCTAssertFalse(kinds.reads(library))
        kinds.learn(library, from: [ebook], complete: false)
        XCTAssertFalse(kinds.reads(library), "A first page of ebooks says nothing about the pages after it")
        kinds.learn(library, from: [ebook], complete: true)
        XCTAssertTrue(LibraryKinds(defaults: defaults).reads(library))
        kinds.open(try AccountIdentity(server: "https://books.example", userID: "other"))
        XCTAssertFalse(kinds.reads(library), "Another account may see audiobooks this one cannot")
        kinds.open(nil)
        kinds.learn(library, from: [ebook, audio], complete: false)
        XCTAssertFalse(LibraryKinds(defaults: defaults).reads(library))
    }
    func testTheServersOwnAnswerWins() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "library-kinds")); defaults.set(["l": true], forKey: "previewReadingLibraries")
        let library: Library = try decode(["id": "l", "name": "Shelf", "mediaType": "book", "mediaKinds": ["audio", "ebook"]])
        let kinds = LibraryKinds(defaults: defaults)
        XCTAssertFalse(kinds.reads(library))
        kinds.declare([try decode(["id": "l", "name": "Shelf", "mediaType": "book", "mediaKinds": ["ebook"]])])
        XCTAssertTrue(kinds.reads(library), "A refreshed library list replaces what an open screen was given")
    }
    private func decode<Value: Decodable>(_ value: [String: Any]) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONSerialization.data(withJSONObject: value))
    }
}
