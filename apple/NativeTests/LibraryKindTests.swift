import XCTest

@MainActor final class LibraryKindTests: XCTestCase {
    func testAnotherServersEbookLibraryIsLearnedAndRemembered() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "library-kinds")); defaults.removePersistentDomain(forName: "library-kinds")
        let library: Library = try decode(["id": "l", "name": "Shelf", "mediaType": "book"])
        let ebook: LibraryItem = try decode(["id": "e", "mediaType": "book", "media": ["metadata": ["title": "Read"], "ebookFormat": "epub", "numTracks": 0]])
        let audio: LibraryItem = try decode(["id": "a", "mediaType": "book", "media": ["metadata": ["title": "Heard"], "numTracks": 1, "duration": 60]])
        let kinds = LibraryKinds(defaults: defaults)
        XCTAssertFalse(kinds.reads(library))
        kinds.learn(library, from: [ebook])
        XCTAssertTrue(LibraryKinds(defaults: defaults).reads(library))
        kinds.learn(library, from: [ebook, audio])
        XCTAssertFalse(LibraryKinds(defaults: defaults).reads(library))
    }
    func testTheServersOwnAnswerWins() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "library-kinds")); defaults.set(["l": true], forKey: "previewReadingLibraries")
        let library: Library = try decode(["id": "l", "name": "Shelf", "mediaType": "book", "mediaKinds": ["audio", "ebook"]])
        XCTAssertFalse(LibraryKinds(defaults: defaults).reads(library))
    }
    private func decode<Value: Decodable>(_ value: [String: Any]) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONSerialization.data(withJSONObject: value))
    }
}
