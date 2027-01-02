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
        BookAnnotation(kind: .highlight, format: "epub", location: "synthetic(\(text))", fraction: fraction, text: text)
    }
    private func changes(_ request: StubServer.Request) -> [[String: Any]] { request.json?["changes"] as? [[String: Any]] ?? [] }
    private func id(_ change: [String: Any]) -> String { change["id"] as? String ?? "" }
    private func versions(_ change: [String: Any]) -> [String] { change["versions"] as? [String] ?? [] }
    /// What the server has, with the ones that were removed.
    private var held: [String: [String: Any]] = [:]
    private var turnedDown: Set<String> = []
    /// Takes changes the way `web/src/server/annotations.ts` does.
    private func answer(_ request: StubServer.Request) -> StubServer.Response {
        let sent = changes(request)
        if sent.contains(where: { turnedDown.contains(id($0)) }) { return .json(400, [:]) }
        for change in sent {
            let old = held[id(change)]
            if let old, old["deleted"] != nil || !versions(change).contains(versions(old).last!) || versions(old).contains(versions(change).last!) { continue }
            held[id(change)] = change
        }
        return .json(200, ["annotations": held.values.filter { $0["deleted"] == nil }, "removed": held.values.filter { $0["deleted"] != nil }])
    }
    private func answering() { stub.route("POST", path) { [self] in answer($0) } }
    /// A second device of the same reader.
    private func device() -> AnnotationStore { AnnotationStore(file: folder.appendingPathComponent(UUID().uuidString + ".json")) }
    private func synced(_ stores: AnnotationStore...) async throws {
        for store in stores { store.retry(api: api); store.sync(api: api, place: book.place); try await settled() }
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
        answering()
        relaunched.sync(api: api)
        try await until("Both were sent") { stub.requests("POST", path).last.map { Set(changes($0).compactMap { $0["id"] as? String }) } == [later.id, sooner.id] }
        try await settled()
        let sent = stub.requests("POST", path).count
        relaunched.sync(api: api)
        try await settled()
        XCTAssertEqual(stub.requests("POST", path).count, sent, "What the server has is not sent again")
    }

    func testEachDeviceKeepsWhatOnlyItChanged() async throws {
        answering()
        let phone = AnnotationStore(file: file), pad = device()
        phone.save(highlight("Passage"), in: book); phone.save(highlight("Gone", at: 0.9), in: book)
        try await synced(phone, pad)
        XCTAssertEqual(pad.annotations(in: book).map(\.text), ["Passage", "Gone"])

        var painted = phone.annotations(in: book)[0], noted = painted
        painted.color = "blue"; noted.note = "From the iPad"
        phone.save(painted, in: book); phone.remove([phone.annotations(in: book)[1]], in: book)
        pad.save(noted, in: book)
        try await synced(phone, pad, phone)
        for store in [phone, pad] {
            XCTAssertEqual(store.annotations(in: book).map { [$0.text, $0.color, $0.note] }, [["Passage", "blue", "From the iPad"]])
        }
    }

    func testNotesWrittenOnTwoDevicesAreJoinedAndOutliveARemoval() async throws {
        answering()
        let phone = AnnotationStore(file: file), pad = device()
        phone.save(highlight("Passage"), in: book)
        try await synced(phone, pad)
        var mine = phone.annotations(in: book)[0], theirs = mine
        mine.note = "ship"; theirs.note = "do not ship"
        phone.save(mine, in: book); pad.save(theirs, in: book)
        try await synced(phone, pad, phone)
        XCTAssertEqual(phone.annotations(in: book).map(\.note), ["ship\n\ndo not ship"])
        XCTAssertEqual(pad.annotations(in: book), phone.annotations(in: book))

        phone.remove(phone.annotations(in: book), in: book)
        var longer = pad.annotations(in: book)[0]
        longer.note += ", and more"
        pad.save(longer, in: book)
        try await synced(phone, pad, phone)
        XCTAssertEqual(phone.annotations(in: book).map(\.note), [longer.note])
    }

    func testAChangeSentAgainAfterALostAnswerDoesNotUndoARemoval() async throws {
        answering()
        let phone = AnnotationStore(file: file), pad = device()
        stub.route("POST", path) { [self] in _ = answer($0); return .lost }
        var mark = highlight("Passage")
        mark.note = "Read on the iPad before it was removed there"
        phone.save(mark, in: book)
        try await synced(phone)
        answering()
        try await synced(pad)
        pad.remove(pad.annotations(in: book), in: book)
        try await synced(pad, phone)
        XCTAssertTrue(phone.annotations(in: book).isEmpty)
        XCTAssertEqual(held.values.filter { $0["deleted"] == nil }.count, 0)
    }

    func testAnEditMadeWhileAnEarlierOneIsOnItsWayIsKeptAndSent() async throws {
        let gate = DispatchSemaphore(value: 0), store = AnnotationStore(file: file)
        stub.route("POST", path) { [self] in .held(gate, answer($0)) }
        store.save(highlight("Passage"), in: book)
        store.sync(api: api)
        try await until("The first version is on its way") { stub.requests("POST", path).count == 1 }
        var second = store.annotations(in: book)[0]
        second.note = "Written meanwhile"
        store.save(second, in: book)
        answering()
        gate.signal()
        try await until("The note was sent") { held.values.first?["note"] as? String == "Written meanwhile" }
        try await settled()
        XCTAssertEqual(store.annotations(in: book).map(\.note), ["Written meanwhile"])
    }

    func testAnEditAfterALostAnswerReplacesWhatThisDeviceSentBefore() async throws {
        let store = AnnotationStore(file: file)
        stub.route("POST", path) { [self] in _ = answer($0); return .lost }
        var mark = highlight("Passage")
        mark.note = "First words"; mark.color = "blue"
        store.save(mark, in: book)
        try await synced(store)
        mark.note = "Other words"; mark.color = "yellow"
        store.save(mark, in: book)
        try await synced(store)
        answering()
        try await synced(store)
        XCTAssertEqual(store.annotations(in: book).map { [$0.note, $0.color] }, [["Other words", "yellow"]])
        XCTAssertEqual(held.values.first?["note"] as? String, "Other words")
    }

    func testAnAttemptThatNeverArrivedDoesNotClaimTheSameWordsFromAnotherDevice() async throws {
        answering()
        let phone = AnnotationStore(file: file), pad = device()
        phone.save(highlight("Passage"), in: book)
        try await synced(phone, pad)
        var mark = phone.annotations(in: book)[0]
        mark.note = "Check citation"
        stub.route("POST", path) { _ in .lost }
        phone.save(mark, in: book)
        try await synced(phone)
        mark.note = ""
        phone.save(mark, in: book)
        answering()
        mark.note = "Check citation"
        pad.save(mark, in: book)
        try await synced(pad, phone, pad)
        for store in [phone, pad] { XCTAssertEqual(store.annotations(in: book).map(\.note), ["Check citation"]) }
    }

    func testAfterAnOlderBackupEveryDeviceStillEndsUpWithTheLatestNote() async throws {
        for padFirst in [false, true] {
            held = [:]
            answering()
            let phone = device(), pad = device()
            phone.save(highlight("Passage"), in: book)
            try await synced(phone, pad)
            let backup = held
            var noted = phone.annotations(in: book)[0]
            noted.note = "After the backup"
            phone.save(noted, in: book)
            try await synced(phone)
            held = backup
            var painted = (padFirst ? pad : phone).annotations(in: book)[0]
            painted.color = "blue"
            (padFirst ? pad : phone).save(painted, in: book)
            try await synced(padFirst ? pad : phone, phone, pad)
            for store in [phone, pad] { XCTAssertEqual(store.annotations(in: book).map { [$0.note, $0.color] }, [["After the backup", "blue"]]) }
            XCTAssertEqual(pad.annotations(in: book), phone.annotations(in: book))
        }
    }

    func testAJoinedHighlightRemovedElsewhereKeepsItsPartsUntilItIsSafe() async throws {
        answering()
        let phone = AnnotationStore(file: file), pad = device()
        var third = highlight("Three", at: 0.7)
        third.note = "On the third"
        phone.save(highlight("One"), in: book); phone.save(highlight("Two", at: 0.6), in: book); phone.save(third, in: book)
        try await synced(phone, pad)
        pad.remove(Array(pad.annotations(in: book).prefix(2)), in: book)
        try await synced(pad)

        let (first, second) = (phone.annotations(in: book)[0], phone.annotations(in: book)[1])
        func joined(_ text: String, _ kept: BookAnnotation, _ other: BookAnnotation) {
            var mark = kept
            mark.text = text; mark.location = "synthetic(\(text))"; mark.note = third.note
            phone.save(mark, replacing: [other], in: book)
        }
        joined("Two to three", second, third); joined("All", first, second)
        stub.route("POST", path) { [self] request in changes(request).contains { $0["text"] as? String == "All" } ? .json(400, [:]) : answer(request) }
        try await synced(phone, phone, pad)
        XCTAssertEqual(pad.annotations(in: book).map(\.note), ["On the third"])
        answering()
        try await synced(phone, pad)
        XCTAssertEqual(pad.annotations(in: book).map { [$0.text, $0.note] }, [["All", "On the third"]])
    }

    func testAPassageThatGrewElsewhereOutlivesAnOlderRemovalAndAnotherGrowth() async throws {
        answering()
        let phone = AnnotationStore(file: file), pad = device()
        func grown(_ text: String, _ store: AnnotationStore) -> BookAnnotation {
            var mark = store.annotations(in: book)[0]
            mark.text = text; mark.location = "synthetic(\(text))"
            return mark
        }
        phone.save(highlight("One"), in: book)
        try await synced(phone, pad)
        pad.save(grown("One and two", pad), in: book); phone.remove(phone.annotations(in: book), in: book)
        try await synced(pad, phone, pad)
        for store in [phone, pad] { XCTAssertEqual(store.annotations(in: book).map(\.text), ["One and two"]) }

        pad.save(grown("One to three", pad), in: book); phone.save(grown("Zero to two", phone), in: book)
        try await synced(pad, phone, pad)
        for store in [phone, pad] { XCTAssertEqual(Set(store.annotations(in: book).map(\.text)), ["One to three", "Zero to two"]) }
    }

    func testAJoinedPassageOutlivesARemovalOnARestoredServer() async throws {
        answering()
        let phone = AnnotationStore(file: file), pad = device()
        phone.save(highlight("One"), in: book); phone.save(highlight("Two", at: 0.6), in: book)
        try await synced(phone)
        let backup = held
        var painted = phone.annotations(in: book)[0]
        painted.color = "blue"
        phone.save(painted, in: book)
        try await synced(phone, pad)

        var joined = pad.annotations(in: book)[0]
        joined.text = "One and two"; joined.location = "synthetic(One and two)"
        pad.save(joined, replacing: [pad.annotations(in: book)[1]], in: book)
        held = backup
        let fresh = device()
        try await synced(fresh)
        fresh.remove([fresh.annotations(in: book)[0]], in: book)
        try await synced(fresh, pad, fresh)
        for store in [pad, fresh] { XCTAssertEqual(store.annotations(in: book).map(\.text), ["One and two"]) }
    }

    func testAnAnswerChangedElsewhereDoesNotTakeTheSameAnswerFromAJoinedNote() async throws {
        answering()
        let phone = AnnotationStore(file: file), pad = device()
        var mark = highlight("Passage")
        mark.note = "First question?\n\nNo"
        phone.save(mark, in: book)
        try await synced(phone, pad)
        var theirs = mark
        theirs.note = "First question?\n\nYes"; mark.note += "\n\nSecond question?\n\nNo"
        pad.save(theirs, in: book); phone.save(mark, in: book)
        try await synced(pad, phone, pad)
        XCTAssertEqual(pad.annotations(in: book).map(\.note), [theirs.note + "\n\n" + mark.note])
        XCTAssertEqual(phone.annotations(in: book), pad.annotations(in: book))
    }

    func testAServerRestoredFromAnOlderBackupGetsBackWhatItLost() async throws {
        answering()
        let store = AnnotationStore(file: file)
        store.save(highlight("Before the backup"), in: book)
        try await synced(store)
        let backup = held
        var noted = store.annotations(in: book)[0]
        noted.note = "After it"
        store.save(noted, in: book); store.save(highlight("After it too", at: 0.9), in: book)
        try await synced(store)
        held = backup
        try await synced(store)
        XCTAssertEqual(Set(held.values.compactMap { $0["note"] as? String }), ["After it", ""])
        XCTAssertEqual(Set(held.values.compactMap { $0["text"] as? String }), ["Before the backup", "After it too"])
        XCTAssertEqual(store.annotations(in: book).map(\.note), ["After it", ""])
    }

    func testAChangeTheServerTurnsDownHoldsUpNothingAndLosesNothing() async throws {
        answering()
        let store = AnnotationStore(file: file), pad = device()
        store.save(highlight("One"), in: book); store.save(highlight("Two", at: 0.6), in: book)
        try await synced(store, pad)
        let parts = store.annotations(in: book), joined = highlight("One and two")
        turnedDown = [joined.id]
        store.save(joined, replacing: parts, in: book); store.save(highlight("Other", at: 0.9), in: book)
        try await synced(store, pad)
        XCTAssertEqual(store.annotations(in: book).map(\.text), ["One and two", "Other"])
        XCTAssertNotNil(store.rejection(in: book), "The reader must hear that one is only here")
        XCTAssertEqual(pad.annotations(in: book).map(\.text), ["One", "Two", "Other"], "What a mark replaces stays until the mark is safe")

        stub.route("POST", path) { _ in .lost }
        try await synced(store)
        XCTAssertNotNil(store.rejection(in: book), "A server out of reach settles nothing")

        answering()
        turnedDown = []
        try await synced(store, pad)
        XCTAssertNil(store.rejection(in: book))
        XCTAssertEqual(pad.annotations(in: book).map(\.text), ["One and two", "Other"])
    }

    func testAnOpenBookIsReadAgainWhenTheConnectionComesBack() async throws {
        answering()
        let pad = device(), store = AnnotationStore(file: file)
        pad.save(highlight("Added meanwhile"), in: book)
        try await synced(pad)
        stub.route("POST", path) { _ in .lost }
        store.open(book, api: api)
        try await settled()
        answering()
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

        answering()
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
