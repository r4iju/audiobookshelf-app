import XCTest
@testable import TVCore

final class ListeningJournalTests: XCTestCase {
    @MainActor
    func testDuplicateRecordIDsAreRejectedWithoutChangingSource() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let journal = try ListeningJournal(file: file)
        _ = try journal.begin(account: account, media: Self.media(), deviceID: "device")
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let records = try XCTUnwrap(document["records"] as? [[String: Any]])
        document["records"] = records + records
        let corrupt = try JSONSerialization.data(withJSONObject: document)
        try corrupt.write(to: file)
        XCTAssertThrowsError(try ListeningJournal(file: file))
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    /// The server refuses a session that ends before it starts.
    @MainActor
    func testListeningAfterAFrozenSyncStaysValidWhenTheClockIsSetBack() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let journal = try ListeningJournal(file: file)
        let start = Date(timeIntervalSince1970: 1_000_000)
        let id = try journal.begin(account: account, media: Self.media(), deviceID: "device", at: start)
        try journal.record(id: id, position: 4, listened: 4, at: start.addingTimeInterval(600))
        let sent = try XCTUnwrap(SentListening(session: XCTUnwrap(journal.pending(account: account).first).payload))
        try journal.freeze(sent, account: account)
        try journal.record(id: id, position: 9, listened: 5, at: start.addingTimeInterval(540))
        try journal.finish(id: id)
        let pending = journal.pending(account: account)
        XCTAssertEqual(pending.map(\.timeListening).sorted(), [4, 5])
        for record in pending {
            XCTAssertLessThanOrEqual(try XCTUnwrap(record.payload["startedAt"] as? Double), try XCTUnwrap(record.payload["updatedAt"] as? Double))
        }
    }

    @MainActor
    func testBoundedJournalEvictsOldRemoteCacheButKeepsPendingListening() throws {
        let suite = "ListeningJournalQA." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let journal = try ListeningJournal(file: file, persistentDefaults: defaults, maximumPersistentBytes: 1500)
        let id = try journal.begin(account: account, media: Self.media(), deviceID: "device")
        try journal.record(id: id, position: 14, listened: 8)
        for index in 0..<100 { try journal.rememberRemotePosition(account: account, itemID: "remote-\(index)", episodeID: nil, time: 2, updatedAt: Double(index)) }
        let reopened = try ListeningJournal(file: file, persistentDefaults: defaults, maximumPersistentBytes: 1500)
        XCTAssertEqual(reopened.pending(account: account).map(\.id), [id])
        XCTAssertEqual(reopened.pending(account: account).first?.timeListening, 8)
        XCTAssertEqual(reopened.cachedPosition(account: account, itemID: "remote-99", episodeID: nil, newerThan: 0), 2)
    }

    @MainActor
    func testOversizedFileJournalCanDrainBeforeSwitchingToPersistentStorage() throws {
        let suite = "ListeningJournalQA." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let old = try ListeningJournal(file: file)
        for _ in 0..<6 { _ = try old.begin(account: account, media: Self.media(), deviceID: "device") }
        let migrated = try ListeningJournal(file: file, persistentDefaults: defaults, maximumPersistentBytes: 1500)
        try migrated.finishRecoveredSessions()
        XCTAssertEqual(migrated.pending(account: account).count, 6)
        XCTAssertThrowsError(try migrated.begin(account: account, media: Self.media(), deviceID: "device"))
        for record in migrated.pending(account: account) { try migrated.acknowledge(record) }
        XCTAssertNotNil(defaults.data(forKey: "NativeListeningJournal"))
        try FileManager.default.removeItem(at: file)
        let reopened = try ListeningJournal(file: file, persistentDefaults: defaults, maximumPersistentBytes: 1500)
        XCTAssertTrue(reopened.pending(account: account).isEmpty)
        XCTAssertNoThrow(try reopened.begin(account: account, media: Self.media(), deviceID: "device"))
    }

    @MainActor
    func testPersistentJournalSurvivesFilePurgeWithoutCrossAccountReplay() throws {
        let suite = "ListeningJournalQA." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("listening.json")
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let other = try AccountIdentity(server: "https://books.example", userID: "another")
        let journal = try ListeningJournal(file: file, persistentDefaults: defaults)
        let id = try journal.begin(account: account, media: Self.media(), deviceID: "device")
        try journal.record(id: id, position: 14, listened: 8)
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        let reopened = try ListeningJournal(file: file, persistentDefaults: defaults)
        try reopened.finishRecoveredSessions()
        let pending = reopened.pending(account: account)
        XCTAssertEqual(pending.map(\.id), [id])
        XCTAssertEqual(pending.first?.timeListening, 8)
        XCTAssertTrue(reopened.pending(account: other).isEmpty)
        try reopened.acknowledge(XCTUnwrap(pending.first))
        XCTAssertTrue(try ListeningJournal(file: file, persistentDefaults: defaults).pending(account: account).isEmpty)
    }

    @MainActor
    func testPersistentCapacityFailureRetainsUnacknowledgedListening() throws {
        let suite = "ListeningJournalQA." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let journal = try ListeningJournal(file: file, persistentDefaults: defaults, maximumPersistentBytes: 1500)
        let id = try journal.begin(account: account, media: Self.media(), deviceID: "device")
        try journal.record(id: id, position: 14, listened: 8)
        let huge = ListeningMedia(itemID: "huge", episodeID: nil, title: String(repeating: "Long title ", count: 1000), author: "Writer", mediaType: "book", duration: 100, startTime: 0)
        XCTAssertThrowsError(try journal.begin(account: account, media: huge, deviceID: "device"))
        let reopened = try ListeningJournal(file: file, persistentDefaults: defaults, maximumPersistentBytes: 1500)
        XCTAssertEqual(reopened.pending(account: account).map(\.id), [id])
        XCTAssertEqual(reopened.pending(account: account).first?.timeListening, 8)
    }

    /// Builds before progress generations saved every position without one, so rewriting the same listening takes more room.
    @MainActor
    func testANearlyFullJournalOfAnEarlierBuildCanStillBeDelivered() throws {
        let suite = "ListeningJournalQA." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let key = "NativeListeningJournal"
        let old = try ListeningJournal(file: file, persistentDefaults: defaults)
        for index in 0..<40 {
            let media = ListeningMedia(itemID: "book-\(index)", episodeID: nil, title: "Book", author: "Writer", mediaType: "book", duration: 100, startTime: 0)
            try old.record(id: old.begin(account: account, media: media, deviceID: "device"), position: 14, listened: 8)
        }
        try old.finishRecoveredSessions()
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: key))) as? [String: Any])
        document["positions"] = try XCTUnwrap(document["positions"] as? [[String: Any]]).map { $0.filter { $0.key != "generation" } }
        defaults.set(try JSONSerialization.data(withJSONObject: document), forKey: key)
        let full = try XCTUnwrap(defaults.data(forKey: key)).count + 20

        let upgraded = try ListeningJournal(file: file, persistentDefaults: defaults, maximumPersistentBytes: full)
        try upgraded.finishRecoveredSessions()
        let reopened = try ListeningJournal(file: file, persistentDefaults: defaults, maximumPersistentBytes: full)
        XCTAssertEqual(reopened.pending(account: account).count, 40)
        XCTAssertEqual(reopened.cachedPosition(account: account, itemID: "book-7", episodeID: nil, newerThan: 0), 14)
        for record in reopened.pending(account: account) { try reopened.acknowledge(record) }
        XCTAssertTrue(reopened.pending(account: account).isEmpty)
        XCTAssertEqual(reopened.cachedPosition(account: account, itemID: "book-7", episodeID: nil, newerThan: 0), 14)
    }

    /// Another device's clock may be behind, and earlier builds saved positions without a generation.
    @MainActor
    func testProgressStartedOverElsewhereReplacesALaterDatedPositionFromBeforeTheDiscard() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let journal = try ListeningJournal(file: file)
        func row(_ item: String, time: Double) throws -> MediaProgress {
            try JSONDecoder().decode(MediaProgress.self, from: Data(#"{"libraryItemId":"\#(item)","currentTime":\#(time),"lastUpdate":1000,"progressGeneration":1}"#.utf8))
        }
        try journal.rememberRemotePosition(account: account, itemID: "unversioned", episodeID: nil, time: 90, updatedAt: 2000)
        try journal.rememberRemotePosition(account: account, itemID: "reset-here", episodeID: nil, time: 0, updatedAt: 2000)
        let media = try Self.media()
        _ = try journal.begin(account: account, media: media, deviceID: "device", at: Date(timeIntervalSince1970: 2))
        try journal.rememberRemoteProgress([row("unversioned", time: 5), row("reset-here", time: 90), row(media.libraryItemID, time: 90)], account: account)
        XCTAssertEqual(journal.cachedPosition(account: account, itemID: "unversioned", episodeID: nil, newerThan: 0), 5)
        XCTAssertEqual(journal.cachedPosition(account: account, itemID: "reset-here", episodeID: nil, newerThan: 0), 0, "An older snapshot brought back a position discarded here")
        XCTAssertEqual(journal.cachedPosition(account: account, itemID: media.libraryItemID, episodeID: nil, newerThan: 0), media.startTime, "Later listening here lost its place")
    }

    @MainActor
    func testCorruptPersistentJournalDoesNotReplayStaleFile() throws {
        let suite = "ListeningJournalQA." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let old = try ListeningJournal(file: file)
        _ = try old.begin(account: account, media: Self.media(), deviceID: "device")
        defaults.set(Data("damaged".utf8), forKey: "NativeListeningJournal")
        XCTAssertThrowsError(try ListeningJournal(file: file, persistentDefaults: defaults))
        XCTAssertEqual(defaults.data(forKey: "NativeListeningJournal"), Data("damaged".utf8))
    }

    @MainActor
    func testOfflineResumeRetainsAcknowledgedPositionButRespectsANewerRemoteSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("listening.json")
        let account = try AccountIdentity(server: "https://Books.Example:443/abs/", userID: "reader")
        let equivalent = try AccountIdentity(server: "https://books.example/abs", userID: "reader")
        let other = try AccountIdentity(server: "https://books.example/abs", userID: "another-reader")
        let journal = try ListeningJournal(file: file)
        let id = try journal.begin(account: account, media: Self.media(), deviceID: "device", at: Date(timeIntervalSince1970: 1000))
        try journal.record(id: id, position: 12, listened: 6, at: Date(timeIntervalSince1970: 1006))
        try journal.finish(id: id)
        try journal.acknowledge(XCTUnwrap(journal.pending(account: account).first))
        let reopened = try ListeningJournal(file: file)
        XCTAssertTrue(reopened.pending(account: equivalent).isEmpty)
        XCTAssertEqual(reopened.cachedPosition(account: equivalent, itemID: "book", episodeID: nil, newerThan: 1_005_000), 12)
        XCTAssertNil(reopened.cachedPosition(account: equivalent, itemID: "book", episodeID: nil, newerThan: 1_007_000))
        XCTAssertNil(reopened.cachedPosition(account: other, itemID: "book", episodeID: nil, newerThan: 0))
        XCTAssertNil(reopened.cachedPosition(account: equivalent, itemID: "book", episodeID: "episode", newerThan: 0))
    }

    @MainActor
    func testRecoveredSessionsKeepUnsentListeningAndRemoveAcknowledgedHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("listening.json")
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let journal = try ListeningJournal(file: file)
        let unsent = try journal.begin(account: account, media: Self.media(), deviceID: "device")
        try journal.record(id: unsent, position: 14, listened: 8)
        let acknowledged = try journal.begin(account: account, media: Self.media(), deviceID: "device")
        let sent = try XCTUnwrap(journal.pending(account: account).first { $0.id == acknowledged })
        try journal.acknowledge(sent)
        let reopened = try ListeningJournal(file: file)
        try reopened.finishRecoveredSessions()
        let pending = reopened.pending(account: account)
        XCTAssertEqual(pending.map(\.id), [unsent])
        XCTAssertEqual(pending.first?.currentTime, 14)
        XCTAssertEqual(pending.first?.timeListening, 8)
        try reopened.acknowledge(XCTUnwrap(pending.first))
        XCTAssertTrue(try ListeningJournal(file: file).pending(account: account).isEmpty)
    }

    @MainActor
    func testUnreadableJournalIsPreservedForRecovery() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let saved = Data("unreadable journal".utf8)
        try saved.write(to: file)
        XCTAssertThrowsError(try ListeningJournal(file: file))
        XCTAssertEqual(try Data(contentsOf: file), saved)
    }

    @MainActor
    func testFailedDiskWriteKeepsPreviouslySavedListening() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("listening.json")
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let journal = try ListeningJournal(file: file)
        let id = try journal.begin(account: account, media: Self.media(), deviceID: "device")
        try journal.record(id: id, position: 9, listened: 3)
        let saved = try Data(contentsOf: file)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertThrowsError(try journal.record(id: id, position: 14, listened: 5))
        XCTAssertEqual(journal.pending(account: account).first?.currentTime, 9)
        XCTAssertEqual(journal.pending(account: account).first?.timeListening, 3)
        try FileManager.default.removeItem(at: file)
        try saved.write(to: file)
        XCTAssertEqual(try ListeningJournal(file: file).pending(account: account).first?.currentTime, 9)
    }

    @MainActor
    func testPersistedListeningReopensWithCumulativeTotalsAndAccountIsolation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("listening.json")
        let account = try AccountIdentity(server: "https://Books.Example:443/abs/", userID: "reader")
        let other = try AccountIdentity(server: "https://books.example/abs", userID: "another-reader")
        let journal = try ListeningJournal(file: file)
        let id = try journal.begin(account: account, media: Self.media(), deviceID: "device", at: Date(timeIntervalSince1970: 1000))
        try journal.record(id: id, position: 12, listened: 6, at: Date(timeIntervalSince1970: 1006))
        let reopened = try ListeningJournal(file: file)
        let equivalent = try AccountIdentity(server: "https://books.example/abs", userID: "reader")
        let record = try XCTUnwrap(reopened.pending(account: equivalent).first)
        XCTAssertEqual(record.currentTime, 12)
        XCTAssertEqual(record.timeListening, 6)
        XCTAssertEqual(record.updatedAt, 1_006_000)
        XCTAssertTrue(reopened.pending(account: other).isEmpty)
        try reopened.record(id: id, position: 14, listened: 2, at: Date(timeIntervalSince1970: 1008))
        XCTAssertEqual(try ListeningJournal(file: file).pending(account: equivalent).first?.timeListening, 8)
    }

    @MainActor
    func testAcknowledgingAnOlderSnapshotDoesNotRetireNewerListening() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("listening.json")
        let account = try AccountIdentity(server: "https://books.example", userID: "reader")
        let journal = try ListeningJournal(file: file)
        let id = try journal.begin(account: account, media: Self.media(), deviceID: "device", at: Date(timeIntervalSince1970: 1000))
        try journal.record(id: id, position: 9, listened: 3, at: Date(timeIntervalSince1970: 1003))
        let sent = try XCTUnwrap(journal.pending(account: account).first)
        try journal.record(id: id, position: 10, listened: 1, at: Date(timeIntervalSince1970: 1004))
        try journal.acknowledge(sent)
        let reopened = try ListeningJournal(file: file)
        XCTAssertEqual(reopened.pending(account: account).first?.currentTime, 10)
        try reopened.finish(id: id)
        let latest = try XCTUnwrap(reopened.pending(account: account).first)
        try reopened.acknowledge(latest)
        XCTAssertTrue(try ListeningJournal(file: file).pending(account: account).isEmpty)
    }

    private static func media() throws -> ListeningMedia {
        let item = try JSONDecoder().decode(LibraryItem.self, from: Data(#"{"id":"book","mediaType":"book","media":{"metadata":{"title":"A Story","authorName":"Writer"},"duration":20}}"#.utf8))
        let session = try JSONDecoder().decode(PlaybackSession.self, from: Data(#"{"id":"stream","currentTime":6,"duration":20,"audioTracks":[{"contentUrl":"/audio/0","startOffset":0,"duration":20}]}"#.utf8))
        return ListeningMedia(item: item, session: session)
    }
}
