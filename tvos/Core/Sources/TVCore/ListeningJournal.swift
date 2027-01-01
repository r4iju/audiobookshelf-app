import Foundation

public struct AccountIdentity: Codable, Hashable, Sendable {
    public let server: String
    public let userID: String

    public init(server: String, userID: String) throws {
        guard !userID.isEmpty else { throw APIError.signInRequired }
        var address = URLComponents(url: try ServerAddress(server).base, resolvingAgainstBaseURL: false)!
        address.scheme = address.scheme?.lowercased()
        address.host = address.host?.lowercased()
        if address.scheme == "https" && address.port == 443 || address.scheme == "http" && address.port == 80 { address.port = nil }
        while address.path.hasSuffix("/") { address.path.removeLast() }
        self.server = address.url!.absoluteString
        self.userID = userID
    }
}

public struct ListeningMedia: Codable, Sendable {
    public let libraryItemID: String
    public let episodeID: String?
    public let title: String
    public let author: String
    public let mediaType: String
    public let duration: Double
    public let startTime: Double
    public let progressGeneration: Int?

    public init(itemID: String, episodeID: String?, title: String, author: String, mediaType: String, duration: Double, startTime: Double, progressGeneration: Int? = nil) {
        self.libraryItemID = itemID; self.episodeID = episodeID; self.title = title; self.author = author
        self.mediaType = mediaType; self.duration = duration; self.startTime = startTime
        self.progressGeneration = progressGeneration
    }

    public init(item: LibraryItem, episode: Episode? = nil, session: PlaybackSession) {
        libraryItemID = item.id
        episodeID = episode?.id
        title = episode?.title ?? item.title
        author = item.author
        mediaType = item.mediaType
        duration = session.duration
        startTime = session.currentTime
        progressGeneration = session.progressGeneration ?? item.progressGenerations?[episode?.id ?? ""] ?? item.progressGeneration
    }
}

public struct ListeningRecord: Codable, Identifiable, Sendable {
    public let id: String
    public let account: AccountIdentity
    public let media: ListeningMedia
    public let deviceID: String
    public let startedAt: Double
    public fileprivate(set) var updatedAt: Double
    public fileprivate(set) var currentTime: Double
    public fileprivate(set) var timeListening: Double
    fileprivate var revision: UInt64
    fileprivate var acknowledged: UInt64
    fileprivate var closed: Bool
    /// The ID its player records under once an earlier part was frozen; nil means `id`.
    fileprivate var player: String?
    /// Kept exactly as sent; see `ListeningJournal.freeze`.
    fileprivate var frozen: Bool?

    fileprivate func records(for player: String) -> Bool { (self.player ?? id) == player && !closed && frozen != true }

    var payload: [String: Any] {
        ["id": id, "libraryItemId": media.libraryItemID, "episodeId": media.episodeID as Any? ?? NSNull(),
         "mediaType": media.mediaType, "mediaMetadata": ["title": media.title, "authorName": media.author],
         "displayTitle": media.title, "displayAuthor": media.author, "duration": media.duration,
         "playMethod": 0, "mediaPlayer": "AVPlayer", "startTime": media.startTime,
         "currentTime": currentTime, "timeListening": timeListening, "startedAt": startedAt, "updatedAt": updatedAt,
         "revision": revision, "progressGeneration": media.progressGeneration as Any? ?? 0]
    }
}

/// The values a listening session was sent with.
public struct SentListening {
    let id: String
    /// Nil when sent by a build that did not number its syncs.
    let revision: UInt64?
    let currentTime: Double
    let timeListening: Double
    let updatedAt: Double

    /// `session` is an entry of a `local-all` request body.
    public init?(session: [String: Any]) {
        guard let id = session["id"] as? String,
              let currentTime = session["currentTime"] as? Double, let timeListening = session["timeListening"] as? Double,
              let updatedAt = session["updatedAt"] as? Double else { return nil }
        self.id = id; revision = (session["revision"] as? NSNumber)?.uint64Value; self.currentTime = currentTime; self.timeListening = timeListening; self.updatedAt = updatedAt
    }
}

@MainActor public final class ListeningJournal {
    private struct Document: Codable {
        let version: Int
        var records: [ListeningRecord]
        var positions: [Position]?
    }
    private struct Position: Codable, Equatable {
        let account: AccountIdentity
        let itemID: String
        let episodeID: String?
        let time: Double
        let updatedAt: Double
        /// How often the progress had been discarded when this position was reached; nil when not known.
        var generation: Int?
    }
    public enum Failure: LocalizedError {
        case invalidData, storageFull
        public var errorDescription: String? {
            switch self {
            case .invalidData: return CoreText.text("Saved listening data could not be read or updated. Keep the app's data for recovery and try again.")
            case .storageFull: return CoreText.text("Saved listening storage is full. Connect to the server to save pending listening before continuing.")
            }
        }
    }
    private let file: URL
    private let persistentDefaults: UserDefaults?
    private let maximumPersistentBytes: Int
    private let persistentKey = "NativeListeningJournal"
    private var drainingLegacy = false
    private var records: [ListeningRecord]
    private var positions: [Position]

    public init(file: URL, persistentDefaults: UserDefaults? = nil, maximumPersistentBytes: Int = 256_000) throws {
        self.file = file
        self.persistentDefaults = persistentDefaults
        self.maximumPersistentBytes = maximumPersistentBytes
        let data: Data?
        if let stored = persistentDefaults?.object(forKey: persistentKey) {
            guard let value = stored as? Data else { throw Failure.invalidData }
            data = value
        } else if FileManager.default.fileExists(atPath: file.path) { data = try Data(contentsOf: file) }
        else { data = nil }
        drainingLegacy = persistentDefaults != nil && persistentDefaults?.object(forKey: persistentKey) == nil && (data?.count ?? 0) > maximumPersistentBytes
        if let data {
            let saved = try JSONDecoder().decode(Document.self, from: data)
            guard saved.version == 1, Set(saved.records.map(\.id)).count == saved.records.count,
                  saved.records.allSatisfy({ !$0.id.isEmpty && !$0.deviceID.isEmpty && !$0.media.libraryItemID.isEmpty &&
                      $0.media.duration.isFinite && $0.media.duration > 0 && $0.media.startTime.isFinite &&
                      $0.currentTime.isFinite && $0.currentTime >= 0 && $0.currentTime <= $0.media.duration &&
                      $0.timeListening.isFinite && $0.timeListening >= 0 && $0.startedAt.isFinite && $0.updatedAt.isFinite &&
                      $0.revision > 0 && $0.revision < UInt64.max && $0.acknowledged <= $0.revision
                  }) else { throw Failure.invalidData }
            records = saved.records
            positions = saved.positions ?? []
            guard positions.allSatisfy({ $0.time.isFinite && $0.time >= 0 && $0.updatedAt.isFinite }) else { throw Failure.invalidData }
            for record in records { remember(record, in: &positions) }
        } else { records = []; positions = [] }
    }

    public func begin(account: AccountIdentity, media: ListeningMedia, deviceID: String, at date: Date = Date()) throws -> String {
        guard !drainingLegacy else { throw Failure.storageFull }
        guard media.duration.isFinite, media.duration > 0, media.startTime.isFinite else { throw Failure.invalidData }
        let id = UUID().uuidString.lowercased()
        let time = date.timeIntervalSince1970 * 1000
        let record = ListeningRecord(id: id, account: account, media: media, deviceID: deviceID, startedAt: time, updatedAt: time,
                                     currentTime: min(max(media.startTime, 0), media.duration), timeListening: 0, revision: 1, acknowledged: 0, closed: false)
        var nextPositions = positions
        remember(record, in: &nextPositions)
        try commit(records + [record], positions: nextPositions)
        return id
    }

    public func record(id: String, position: Double, listened: Double, at date: Date = Date()) throws {
        guard !drainingLegacy else { throw Failure.storageFull }
        guard position.isFinite, listened.isFinite, listened >= 0,
              let index = records.firstIndex(where: { $0.records(for: id) }) else { throw Failure.invalidData }
        var next = records
        next[index].currentTime = min(max(position, 0), next[index].media.duration)
        next[index].timeListening += listened
        next[index].updatedAt = date.timeIntervalSince1970 * 1000
        guard next[index].timeListening.isFinite, next[index].revision < .max else { throw Failure.invalidData }
        next[index].revision += 1
        var nextPositions = positions
        remember(next[index], in: &nextPositions)
        try commit(next, positions: nextPositions)
    }

    public func finish(id: String) throws {
        guard let index = records.firstIndex(where: { $0.records(for: id) }) else { return }
        var next = records
        next[index].closed = true
        if next[index].acknowledged == next[index].revision { next.remove(at: index) }
        try commit(next)
    }

    public func pending(account: AccountIdentity) -> [ListeningRecord] {
        records.filter { $0.account == account && $0.revision > $0.acknowledged }
            .sorted { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt < $1.updatedAt }
    }

    public func cachedPosition(account: AccountIdentity, itemID: String, episodeID: String?, newerThan: Double) -> Double? {
        positions.first { $0.account == account && $0.itemID == itemID && $0.episodeID == episodeID && $0.updatedAt >= newerThan }?.time
    }

    /// The newest known position, unless the progress was discarded after it was reached.
    public func cachedPosition(for media: ListeningMedia, account: AccountIdentity) -> Double? {
        guard let position = positions.first(where: { $0.account == account && $0.itemID == media.libraryItemID && $0.episodeID == media.episodeID }),
              position.generation.map({ $0 == media.progressGeneration ?? 0 }) ?? true else { return nil }
        return position.time
    }

    /// How often the progress had been discarded at the cached position; nil when not known.
    public func cachedGeneration(account: AccountIdentity, itemID: String, episodeID: String?, newerThan: Double) -> Int? {
        positions.first { $0.account == account && $0.itemID == itemID && $0.episodeID == episodeID && $0.updatedAt >= newerThan }?.generation
    }

    /// Whether the session is still kept, so it may be sent again.
    public func holds(id: String) -> Bool { records.contains { $0.id == id } }

    /// Remembers every position of the server that is newer than the one known here, in one save.
    public func rememberRemoteProgress(_ rows: [MediaProgress], account: AccountIdentity) throws {
        struct Title: Hashable { let itemID: String, episodeID: String? }
        var next = positions
        var known: [Title: Int] = [:]
        for (index, position) in next.enumerated() where position.account == account { known[Title(itemID: position.itemID, episodeID: position.episodeID)] = index }
        var changed = false
        for row in rows {
            guard let time = row.currentTime, let updatedAt = row.lastUpdate else { continue }
            guard time.isFinite, time >= 0, updatedAt.isFinite else { throw Failure.invalidData }
            let position = Position(account: account, itemID: row.libraryItemId, episodeID: row.episodeId, time: time, updatedAt: updatedAt, generation: row.progressGeneration)
            let title = Title(itemID: position.itemID, episodeID: position.episodeID)
            if let index = known[title] {
                let old = next[index]
                // A position kept without its number of discards may be from before one, whatever the clocks say. Zero is kept:
                // it may be a discard made here, which an older snapshot must not undo.
                let startedOver = old.generation == nil && old.time != 0 && (position.generation ?? 0) > 0
                guard startedOver || old.updatedAt < updatedAt || old.updatedAt == updatedAt && (old.time != time || old.generation != position.generation) else { continue }
                next[index] = position
            } else {
                known[title] = next.count
                next.append(position)
            }
            changed = true
        }
        if changed { try commit(records, positions: next) }
    }

    public func rememberRemotePosition(account: AccountIdentity, itemID: String, episodeID: String?, time: Double, updatedAt: Double) throws {
        guard time.isFinite, time >= 0, updatedAt.isFinite else { throw Failure.invalidData }
        var next = positions
        let position = Position(account: account, itemID: itemID, episodeID: episodeID, time: time, updatedAt: updatedAt)
        remember(position, in: &next)
        try commit(records, positions: next)
    }

    public func acknowledge(_ sent: ListeningRecord) throws {
        guard let index = records.firstIndex(where: { $0.id == sent.id && $0.account == sent.account }) else { return }
        var next = records
        next[index].acknowledged = max(next[index].acknowledged, min(sent.revision, next[index].revision))
        if next[index].closed && next[index].acknowledged == next[index].revision { next.remove(at: index) }
        try commit(next)
    }

    /// Keeps the session of a sync that got no answer exactly as it was sent: the server may still apply that
    /// sync after any later one, so the session is never sent with another total. Listening after it continues
    /// in a new session holding only what came later, under the same player ID. Freezing again changes nothing.
    public func freeze(_ sent: SentListening, account: AccountIdentity) throws {
        guard let index = records.firstIndex(where: { $0.id == sent.id && $0.account == account && $0.frozen != true }) else { return }
        let current = records[index]
        let revision: UInt64, changed: Bool
        if let known = sent.revision {
            guard known > 0, known <= current.revision else { throw Failure.invalidData }
            revision = known; changed = current.revision > known
        } else {
            changed = sent.currentTime != current.currentTime || sent.timeListening != current.timeListening || sent.updatedAt != current.updatedAt
            revision = changed ? current.acknowledged + 1 : current.revision
        }
        guard revision < .max - 1 else { throw Failure.invalidData }
        var next = records
        next[index].currentTime = sent.currentTime
        next[index].timeListening = sent.timeListening
        next[index].updatedAt = sent.updatedAt
        next[index].revision = revision
        next[index].acknowledged = min(current.acknowledged, revision)
        next[index].closed = true
        next[index].player = nil
        next[index].frozen = true
        if !current.closed || changed {
            let media = current.media
            next.insert(ListeningRecord(
                id: UUID().uuidString.lowercased(), account: account,
                media: ListeningMedia(itemID: media.libraryItemID, episodeID: media.episodeID, title: media.title, author: media.author, mediaType: media.mediaType,
                                      duration: media.duration, startTime: sent.currentTime, progressGeneration: media.progressGeneration),
                // Not when the frozen part ended: the clock may have been set back since, and a session that ends before it starts is refused.
                deviceID: current.deviceID, startedAt: current.startedAt, updatedAt: current.updatedAt, currentTime: current.currentTime,
                timeListening: max(current.timeListening - sent.timeListening, 0), revision: changed ? max(current.revision, revision + 1) : revision,
                acknowledged: max(current.acknowledged, revision), closed: current.closed, player: current.player ?? current.id), at: index + 1)
        }
        if next[index].acknowledged == next[index].revision { next.remove(at: index) }
        try commit(next)
    }

    public func finishRecoveredSessions() throws {
        var next = records
        for index in next.indices where !next[index].closed {
            next[index].closed = true
        }
        next.removeAll { $0.closed && $0.revision == $0.acknowledged }
        try commit(next)
    }

    private func remember(_ record: ListeningRecord, in positions: inout [Position]) {
        remember(Position(account: record.account, itemID: record.media.libraryItemID, episodeID: record.media.episodeID, time: record.currentTime, updatedAt: record.updatedAt,
                          generation: record.media.progressGeneration ?? 0), in: &positions)
    }
    private func remember(_ position: Position, in positions: inout [Position]) {
        if let index = positions.firstIndex(where: { $0.account == position.account && $0.itemID == position.itemID && $0.episodeID == position.episodeID }) {
            if positions[index].updatedAt <= position.updatedAt { positions[index] = position }
        } else { positions.append(position) }
    }
    private func commit(_ next: [ListeningRecord], positions nextPositions: [Position]? = nil) throws {
        var savedPositions = nextPositions ?? positions
        var data = try JSONEncoder().encode(Document(version: 1, records: next, positions: savedPositions))
        if let persistentDefaults {
            if data.count > maximumPersistentBytes {
                let required = savedPositions.filter { position in next.contains { $0.account == position.account && $0.media.libraryItemID == position.itemID && $0.media.episodeID == position.episodeID } }
                let optional = savedPositions.filter { position in !next.contains { $0.account == position.account && $0.media.libraryItemID == position.itemID && $0.media.episodeID == position.episodeID } }.sorted { $0.updatedAt > $1.updatedAt }
                savedPositions = required
                data = try JSONEncoder().encode(Document(version: 1, records: next, positions: savedPositions))
                if data.count > maximumPersistentBytes {
                    // Loading derives these from the records again.
                    var derived: [Position] = []
                    for record in next { remember(record, in: &derived) }
                    data = try JSONEncoder().encode(Document(version: 1, records: next, positions: required.filter { !derived.contains($0) }))
                } else {
                    var lower = 0, upper = optional.count
                    while lower < upper {
                        let count = (lower + upper + 1) / 2
                        let candidate = try JSONEncoder().encode(Document(version: 1, records: next, positions: required + optional.prefix(count)))
                        if candidate.count <= maximumPersistentBytes { lower = count } else { upper = count - 1 }
                    }
                    savedPositions = required + optional.prefix(lower)
                    data = try JSONEncoder().encode(Document(version: 1, records: next, positions: savedPositions))
                }
            }
            if data.count > maximumPersistentBytes {
                // A pre-existing oversized file may drain, but cannot accept new listening.
                let existing = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
                guard drainingLegacy, next.allSatisfy({ record in
                    guard let old = existing[record.id] else { return false }
                    return record.revision == old.revision && record.currentTime == old.currentTime && record.timeListening == old.timeListening
                }) else { throw Failure.storageFull }
                try writeFile(data)
            } else {
                let previous = persistentDefaults.object(forKey: persistentKey)
                persistentDefaults.set(data, forKey: persistentKey)
                guard persistentDefaults.synchronize() else {
                    if let previous { persistentDefaults.set(previous, forKey: persistentKey) }
                    else { persistentDefaults.removeObject(forKey: persistentKey) }
                    throw Failure.invalidData
                }
                drainingLegacy = false
            }
        } else { try writeFile(data) }
        records = next
        positions = savedPositions
    }
    private func writeFile(_ data: Data) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = .atomic
        #if os(iOS) || os(tvOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try data.write(to: file, options: options)
    }

}
