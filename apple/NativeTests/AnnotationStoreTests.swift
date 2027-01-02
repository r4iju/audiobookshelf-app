import XCTest

/// Highlights, notes and bookmarks made on this device, against a server that may be away, older or ahead.
@MainActor final class AnnotationStoreTests: XCTestCase {
    private let server = "https://books.example.test/abs"
    private let path = "/abs/api/me/item/book-0/annotations"
    private let stub = StubServer()
    private let credentials = MemoryCredentials()
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("annotations.json") }
    private var api: APIClient!
    private var book: AnnotationStore.Book!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        book = .init(account: try AccountIdentity(server: server, userID: "user-1"), itemID: "book-0", format: "epub")
        credentials.value = Credentials(server: server, accessToken: "SYNTHETIC", refreshToken: nil, userID: "user-1", username: "qa")
        api = APIClient(store: credentials, session: stub.session())
    }

    override func tearDown() async throws {
        StubProtocol.server = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func highlight(_ text: String, at fraction: Double = 0.5) -> BookAnnotation {
        BookAnnotation(kind: .highlight, format: "epub", location: "epubcfi(/6/4!/4/2)", fraction: fraction, text: text)
    }
    private func json(_ annotation: BookAnnotation) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(annotation)) }
    private func answer(_ annotations: [Any] = [], removed: [String] = []) -> StubServer.Response { .json(200, ["annotations": annotations, "removed": removed]) }
    private func changes(_ request: StubServer.Request) -> [[String: Any]] { request.json?["changes"] as? [[String: Any]] ?? [] }
    /// The server keeps what it is sent, and still has `kept`.
    private func keeping(_ kept: [Any] = []) {
        stub.route("POST", path) { [self] request in
            let sent = changes(request)
            return answer(kept + sent.filter { $0["deleted"] == nil }, removed: sent.filter { $0["deleted"] != nil }.compactMap { $0["id"] as? String })
        }
    }
    private func until(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<300 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), what)
    }
    private func settled() async throws { try await Task.sleep(nanoseconds: 150_000_000) }

    func testMarksMadeWhileTheServerIsAwaySurviveARelaunchAndAreSentLater() async throws {
        stub.route("POST", path) { _ in .lost }
        let store = AnnotationStore(file: file), later = highlight("Later", at: 0.8), sooner = highlight("Sooner", at: 0.2)
        store.save(later, in: book); store.save(sooner, in: book)
        store.sync(api: api)
        try await until("The server was asked") { stub.requests("POST", path).count == 1 }

        let relaunched = AnnotationStore(file: file)
        XCTAssertEqual(relaunched.annotations(in: book).map(\.text), ["Sooner", "Later"])
        keeping()
        relaunched.sync(api: api)
        try await until("Both were sent") { stub.requests("POST", path).last.map { Set(changes($0).compactMap { $0["id"] as? String }) } == [later.id, sooner.id] }
        try await settled()
        let sent = stub.requests("POST", path).count
        relaunched.sync(api: api)
        try await settled()
        XCTAssertEqual(stub.requests("POST", path).count, sent, "What the server has is not sent again")
    }

    func testOtherDevicesAddEditAndRemove() async throws {
        keeping()
        let store = AnnotationStore(file: file), edited = highlight("Edited"), removed = highlight("Removed")
        store.save(edited, in: book); store.save(removed, in: book)
        store.sync(api: api)
        try await until("Both were sent") { stub.requests("POST", path).count == 1 }
        try await settled()

        var theirs = edited
        theirs.note = "From the iPad"; theirs.updatedAt += 60_000
        let replacement = try answer([json(theirs), json(highlight("Added", at: 0.9))], removed: [removed.id])
        stub.route("POST", path) { _ in replacement }
        store.sync(api: api, place: book.place)
        try await until("Their changes arrived") { store.annotations(in: book).map(\.text) == ["Edited", "Added"] }
        XCTAssertEqual(store.annotations(in: book).first?.note, "From the iPad")
    }

    func testAnEditMadeWhileAnEarlierOneIsOnItsWayIsKeptAndSent() async throws {
        let gate = DispatchSemaphore(value: 0), first = highlight("Passage")
        let stale = try answer([json(first)])
        stub.route("POST", path) { _ in .held(gate, stale) }
        let store = AnnotationStore(file: file)
        store.save(first, in: book)
        store.sync(api: api)
        try await until("The first version is on its way") { stub.requests("POST", path).count == 1 }

        var second = store.annotations(in: book)[0]
        second.note = "Written meanwhile"
        store.save(second, in: book)
        store.sync(api: api)
        keeping()
        gate.signal()
        try await until("The note was sent") { stub.requests("POST", path).last.map(changes)?.first?["note"] as? String == "Written meanwhile" }
        try await settled()
        XCTAssertEqual(store.annotations(in: book).map(\.note), ["Written meanwhile"])
    }

    func testAServerRestoredFromAnOlderBackupGetsBackWhatItLost() async throws {
        keeping()
        let store = AnnotationStore(file: file), mark = highlight("Kept here")
        store.save(mark, in: book)
        store.sync(api: api)
        try await until("It was sent") { stub.requests("POST", path).count == 1 }
        try await settled()

        store.sync(api: api, place: book.place)
        try await until("It was sent again") { stub.requests("POST", path).count == 3 }
        XCTAssertEqual(changes(stub.requests("POST", path)[2]).compactMap { $0["id"] as? String }, [mark.id])
        XCTAssertEqual(store.annotations(in: book).map(\.text), ["Kept here"])

        try await settled()
        var older = mark
        older.updatedAt -= 60_000; older.text = "From the backup"
        keeping([try json(older)])
        store.sync(api: api, place: book.place)
        try await until("A newer version was sent too") { stub.requests("POST", path).count == 5 }
        XCTAssertEqual(changes(stub.requests("POST", path)[4]).compactMap { $0["text"] as? String }, ["Kept here"])
    }

    func testAChangeTheServerTurnsDownDoesNotHoldUpTheOthers() async throws {
        let store = AnnotationStore(file: file), bad = highlight("Turned down"), good = highlight("Taken"), theirs = try json(highlight("From the iPad"))
        stub.route("POST", path) { [self] request in
            let sent = changes(request)
            return sent.contains { $0["id"] as? String == bad.id } ? .json(400, [:]) : answer([theirs] + sent)
        }
        store.save(bad, in: book); store.save(good, in: book)
        store.sync(api: api)
        try await until("The other one was sent and theirs arrived") { Set(store.annotations(in: book).map(\.text)) == ["Turned down", "Taken", "From the iPad"] }
        XCTAssertNotNil(store.error, "The reader must hear that one was not taken")
    }

    func testAnOpenBookIsReadAgainWhenTheConnectionComesBack() async throws {
        stub.route("POST", path) { _ in .lost }
        let store = AnnotationStore(file: file), added = try answer([json(highlight("Added meanwhile"))])
        store.open(book, api: api)
        try await until("The server was asked") { stub.requests("POST", path).count == 1 }
        try await settled()
        stub.route("POST", path) { _ in added }
        store.retry(api: api)
        try await until("Their change arrived") { store.annotations(in: book).map(\.text) == ["Added meanwhile"] }
    }

    func testAServerWithoutAnnotationsIsNotAskedAgainUntilRetried() async throws {
        let store = AnnotationStore(file: file)
        store.save(highlight("Only here"), in: book)
        store.sync(api: api)
        try await until("The server was asked") { stub.requests("POST", path).count == 1 }
        try await settled()
        store.sync(api: api, place: book.place)
        try await settled()
        XCTAssertEqual(stub.requests("POST", path).count, 1)
        XCTAssertEqual(store.annotations(in: book).map(\.text), ["Only here"])

        keeping()
        store.retry(api: api)
        try await until("It was sent once the server could take it") { stub.requests("POST", path).count == 2 }
    }

    func testAnotherAccountAndAnotherFileKeepTheirOwnMarks() throws {
        let store = AnnotationStore(file: file)
        store.save(highlight("Mine"), in: book)
        XCTAssertTrue(store.annotations(in: .init(account: try AccountIdentity(server: server, userID: "user-2"), itemID: "book-0", format: "epub")).isEmpty)
        XCTAssertTrue(store.annotations(in: .init(account: book.account, itemID: "book-0", format: "epub", file: "extra")).isEmpty)
    }

    func testAFileThatCannotBeReadIsLeftAlone() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unreadable = Data("{\"version\":2}".utf8)
        try unreadable.write(to: file)
        let store = AnnotationStore(file: file)
        XCTAssertNotNil(store.error)
        store.save(highlight("New"), in: book)
        XCTAssertEqual(try Data(contentsOf: file), unreadable)
    }
}
