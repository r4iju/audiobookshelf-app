import Foundation

/// A confirmed progress reset. It is saved before the server row is deleted and removed once this
/// device's copies are discarded, so a failure or relaunch in between finishes it instead of
/// letting those copies recreate the progress.
struct ProgressResetIntent: Codable, Equatable {
    let account: AccountIdentity
    let itemID: String
    let episodeID: String?
    /// The row seen before the delete, or nil when the server held none. Server 2.30 gives a
    /// recreated row a new ID, so deleting this one again never removes later progress.
    let rowID: String?
    /// When the reset was confirmed; copies dated later are newer progress and are kept.
    let requestedAt: Double
    func covers(account: AccountIdentity, itemID: String, episodeID: String?) -> Bool {
        self.account == account && self.itemID == itemID && self.episodeID == episodeID
    }
}

@MainActor final class ListeningSync {
    static var file: URL { ListeningStorage.standard.journalFile }
    /// Where `publications` is kept unless the resets are kept elsewhere.
    static var publicationsFile: URL { ListeningStorage.standard.publicationsFile }
    private let api: APIClient
    private let journal: ListeningJournal?
    private let loadingFailure: Error?
    private struct Transfer {
        let id: UUID
        let task: Task<Void, Error>
    }
    private var request: Transfer?
    /// The titles the server last listed progress for.
    private var listed: (account: AccountIdentity, titles: Set<[String]>)?
    /// Whether the last flush met listening the server did not take. It is kept and sent again.
    private(set) var rejected = false
    private let resetsRecord: SavedRecord
    private var resets: Result<[ProgressResetIntent], Error>
    /// Every progress write this app sends, listening, reading and carried-over data alike.
    let publications: PublicationLedger

    init(api: APIClient, storage: ListeningStorage = .standard, resets: URL? = nil) {
        self.api = api
        if let resets {
            resetsRecord = SavedRecord(file: resets)
            publications = PublicationLedger(file: resets.deletingLastPathComponent().appendingPathComponent("publications.json"))
        } else {
            resetsRecord = storage.resets
            publications = PublicationLedger(record: storage.publications)
        }
        do {
            self.resets = .success(try resetsRecord.read().map { try JSONDecoder().decode([ProgressResetIntent].self, from: $0) } ?? [])
        } catch { self.resets = .failure(error) }
        do {
            let journal = try ListeningJournal(file: storage.journalFile, persistentDefaults: storage.defaults)
            try journal.finishRecoveredSessions()
            self.journal = journal
            loadingFailure = nil
        } catch {
            journal = nil
            loadingFailure = error
        }
    }

    func begin(media: ListeningMedia, deviceID: String) async throws -> String {
        let account = try await api.currentAccount()
        return try loaded().begin(account: account, media: media, deviceID: deviceID)
    }

    func beginOffline(_ audio: OfflineAudio, position: Double, deviceID: String) throws -> String {
        let journal = try loaded()
        // The position may be from after a discard the download does not know of.
        let generation = [audio.media.progressGeneration, journal.cachedGeneration(account: audio.account, itemID: audio.media.libraryItemID, episodeID: audio.media.episodeID, newerThan: audio.serverUpdatedAt)].compactMap { $0 }.max()
        let media = ListeningMedia(itemID: audio.media.libraryItemID, episodeID: audio.media.episodeID, title: audio.media.title, author: audio.media.author, mediaType: audio.media.mediaType, duration: audio.media.duration, startTime: position, progressGeneration: generation)
        return try journal.begin(account: audio.account, media: media, deviceID: deviceID)
    }

    func position(for audio: OfflineAudio) throws -> Double {
        try loaded().cachedPosition(account: audio.account, itemID: audio.media.libraryItemID, episodeID: audio.media.episodeID, newerThan: audio.serverUpdatedAt) ?? audio.serverPosition
    }

    func hasFinished(_ audio: OfflineAudio, serverFinished: Bool) throws -> Bool {
        if let newer = try loaded().cachedPosition(account: audio.account, itemID: audio.media.libraryItemID, episodeID: audio.media.episodeID, newerThan: audio.serverUpdatedAt.nextUp) {
            return newer >= audio.media.duration
        }
        return serverFinished || audio.serverPosition >= audio.media.duration
    }

    /// Whether this device still holds unacknowledged listening for the media or, given a remote
    /// update time, saved a later position for it.
    func hasLocalListening(account: AccountIdentity, itemID: String, episodeID: String?, newerThan remoteUpdatedAt: Double?) throws -> Bool {
        let journal = try loaded()
        if journal.pending(account: account).contains(where: { $0.media.libraryItemID == itemID && $0.media.episodeID == episodeID }) { return true }
        guard let remoteUpdatedAt else { return false }
        return journal.cachedPosition(account: account, itemID: itemID, episodeID: episodeID, newerThan: remoteUpdatedAt.nextUp) != nil
    }

    /// Records that the server held no progress for the media at `time`, so older snapshots cannot
    /// bring back a reset position.
    func forgetPosition(account: AccountIdentity, itemID: String, episodeID: String?, at time: Double) throws {
        try loaded().rememberRemotePosition(account: account, itemID: itemID, episodeID: episodeID, time: 0, updatedAt: time)
    }

    /// Resets confirmed but not finished; throws when they cannot be read.
    func pendingResets() throws -> [ProgressResetIntent] { try resets.get() }

    func beginReset(_ intent: ProgressResetIntent) throws {
        try saveResets(pendingResets().filter { !$0.covers(account: intent.account, itemID: intent.itemID, episodeID: intent.episodeID) } + [intent])
    }

    func finishReset(_ intent: ProgressResetIntent) throws {
        try saveResets(pendingResets().filter { $0 != intent })
    }

    private func saveResets(_ next: [ProgressResetIntent]) throws {
        try resetsRecord.write(JSONEncoder().encode(next))
        resets = .success(next)
    }

    func record(id: String, position: Double, listened: Double) throws {
        try loaded().record(id: id, position: position, listened: listened)
    }

    func finish(id: String) throws { try loaded().finish(id: id) }

    func flush() async throws {
        if let request { return try await request.task.value }
        try Task.checkCancellation()
        let journal = try loaded()
        let account = try await api.currentAccount()
        let transfer = Task { @MainActor in
            // Also covers a sync cut off by the app ending. One that cannot be saved stays held back by the ledger.
            for sent in publications.unansweredListening(account: account) { try? journal.freeze(sent, account: account) }
            publications.settleListening(account: account, holding: journal.holds)
            // Listening that is held back or rejected stays on this device and stops no other.
            var waiting: Set<String> = []
            var rejected = false
            while let next = journal.pending(account: account).first(where: { !waiting.contains($0.id) }) {
                try Task.checkCancellation()
                do {
                    try await api.syncListening(next, issuing: publications.issuing(account: account, itemID: next.media.libraryItemID, episodeID: next.media.episodeID))
                } catch PublicationLedger.Failure.waiting {
                    waiting.insert(next.id)
                    continue
                } catch is APIClient.ListeningRejected {
                    waiting.insert(next.id)
                    rejected = true
                    continue
                }
                // Acknowledges only the revision sent, never later listening.
                try journal.acknowledge(next)
            }
            self.rejected = rejected
            try await refreshPositions(account: account)
        }
        let id = UUID()
        request = Transfer(id: id, task: transfer)
        defer { if request?.id == id { request = nil } }
        try await transfer.value
    }

    private func refreshPositions(account: AccountIdentity) async throws {
        let user = try await api.me()
        guard try await api.currentAccount() == account else { throw CancellationError() }
        try rememberRemoteProgress(user, account: account)
    }

    /// Asks the server for newer positions, waiting no longer than `seconds`. A later answer is still kept. Throws only
    /// when the server no longer accepts the sign-in.
    func refreshPositions(account: AccountIdentity, within seconds: Double) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var waiting: CheckedContinuation<Void, Error>? = continuation
            func proceed(_ result: Result<Void, Error> = .success(())) { waiting?.resume(with: result); waiting = nil }
            Task { @MainActor in
                do { try await refreshPositions(account: account); proceed() }
                catch APIError.signInRequired { proceed(.failure(APIError.signInRequired)) }
                catch { proceed() }
            }
            Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); proceed() }
        }
    }

    /// This device's newest position when the server may not hold it: listening is unsent, or an unanswered
    /// write may have rewound it. Nil once the progress was discarded elsewhere.
    func unsettledPosition(of media: ListeningMedia, account: AccountIdentity) throws -> Double? {
        let itemID = media.libraryItemID, episodeID = media.episodeID
        if try !hasLocalListening(account: account, itemID: itemID, episodeID: episodeID, newerThan: nil) {
            // Everything was delivered, so a server that lists no progress discarded it.
            guard publications.unresolved(account: account, itemID: itemID, episodeID: episodeID),
                  listed.map({ $0.account != account || $0.titles.contains([itemID, episodeID ?? ""]) }) ?? true else { return nil }
        }
        return try loaded().cachedPosition(for: media, account: account)
    }

    func rememberRemoteProgress(_ user: CurrentUser, account: AccountIdentity) throws {
        listed = (account, Set(user.mediaProgress.map { [$0.libraryItemId, $0.episodeId ?? ""] }))
        try loaded().rememberRemoteProgress(user.mediaProgress, account: account)
    }

    func cancelTransfers() async {
        guard let current = request else { return }
        request = nil
        current.task.cancel()
        _ = try? await current.task.value
    }

    private func loaded() throws -> ListeningJournal {
        guard let journal else { throw loadingFailure ?? ListeningJournal.Failure.invalidData }
        return journal
    }
}
