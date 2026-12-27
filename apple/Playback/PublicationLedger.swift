import Foundation

/// Progress writes whose server handler may still be running.
///
/// Server 2.30 has no request barrier or idempotency: a handler keeps running after its client gave
/// up (`PlaybackSessionManager.syncLocalSession`, `MeController.createUpdateMediaProgress`), and if
/// it reaches its progress lookup after a reset's delete it creates a new row, bringing the progress
/// back. A local session sync also replaces the session's total and position unconditionally, and
/// may update progress without comparing times, so a late handler can undo anything sent after it.
/// Only an answer to the exact transmission shows that its handler finished; a replay being
/// accepted, a later read of the row or elapsed time show nothing about it. So every transmission
/// is recorded, with the exact body, before it is sent, and removed only once it was answered or
/// certainly never left this device. While one is unresolved, only an identical write for the same
/// media is sent; anything else waits on this device. A server restart ends every handler, so the
/// owner's confirmation of a restart asked for after them resolves them.
///
/// An unresolved listening sync holds back only its own session: that is never sent with another
/// total, and later listening goes to a new session (`ListeningJournal.freeze`). A late handler can
/// then not undo listened time, and a position it rewinds is still newer on this device. Once that session was
/// delivered, only the fact that its title still has an unanswered write is kept (`settleListening`).
@MainActor final class PublicationLedger {
    struct Write: Codable, Equatable {
        let id: UUID
        let account: AccountIdentity
        let itemID: String
        let episodeID: String?
        let method: String
        let path: String
        /// The body exactly as sent. Headers, and with them the token, are not kept.
        let body: Data?
        let issuedAt: Double
        /// Set, with no body, once the listening of an unanswered sync was delivered by another one.
        var delivered: Bool?

        func concerns(_ other: Write) -> Bool { account == other.account && itemID == other.itemID && episodeID == other.episodeID }

        /// Whether `other` sends exactly this again, so whichever handler runs last leaves the same.
        func repeats(_ other: Write) -> Bool {
            guard method == other.method, path == other.path else { return false }
            if body == other.body { return true }
            // Key order of serialized dictionaries differs between launches.
            guard let body, let otherBody = other.body,
                  let value = try? JSONSerialization.jsonObject(with: body) as? NSObject,
                  let otherValue = try? JSONSerialization.jsonObject(with: otherBody) as? NSObject else { return false }
            return value.isEqual(otherValue)
        }

        /// The listening sessions sent, by ID; nil for any other write.
        var sessions: [String: [String: Any]]? {
            guard method == "POST", path.hasSuffix("/api/session/local-all"), let body,
                  let value = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let sessions = value["sessions"] as? [[String: Any]], !sessions.isEmpty else { return nil }
            var result: [String: [String: Any]] = [:]
            for session in sessions {
                guard let id = session["id"] as? String else { return nil }
                result[id] = session
            }
            return result
        }

        var isListening: Bool { delivered == true || sessions != nil }

        /// Whether both sent the same for a session. Builds that did not send `revision` and `progressGeneration` are
        /// compared by the rest.
        private static func same(_ one: [String: Any], _ other: [String: Any]) -> Bool {
            var one = one, other = other
            for key in ["revision", "progressGeneration"] where one[key] == nil || other[key] == nil { one[key] = nil; other[key] = nil }
            return (one as NSDictionary).isEqual(other as NSDictionary)
        }

        /// Whether this unresolved write must keep `other` from being sent.
        func holdsBack(_ other: Write) -> Bool {
            guard delivered != true, concerns(other), !repeats(other) else { return false }
            guard let sessions else { return true }
            return (other.sessions ?? [:]).contains { id, session in
                sessions[id].map { !Self.same($0, session) } ?? false
            }
        }
    }

    private struct Document: Codable {
        let version: Int
        var writes: [Write]
        /// When an unreadable record was set aside: any write to any server issued before then is unknown.
        var unreadableBefore: Double?
        /// For each server, when a restart was last asked for and confirmed.
        var restarts: [String: Double]
        /// For each server, the restart the owner was asked for and has not confirmed yet.
        var requests: [String: RestartRequest]?
    }

    private struct RestartRequest: Codable {
        let requestedAt: Double
        /// The writes it resolves: a write issued after the request may reach the server after
        /// it restarted.
        let writes: [UUID]
    }

    enum Failure: LocalizedError {
        case unreadable, waiting, restartNotRequested
        var errorDescription: String? {
            switch self {
            case .unreadable:
                return NativeStrings.current("The record of progress sent to the server could not be read or updated, so nothing more is sent. Keep the app's data and try again.")
            case .waiting:
                return NativeStrings.current("An earlier save of this title's progress got no answer, and the server may still apply it over anything sent after it. Later progress is kept on this device until a restart of the Audiobookshelf server is confirmed.")
            case .restartNotRequested:
                return NativeStrings.current("Ask for the server restart first, restart the Audiobookshelf server, then confirm it.")
            }
        }
    }

    private let record: SavedRecord
    private var document: Document?
    /// Live transmissions are barriers, but have not yet lost their answer. Not persisted:
    /// after relaunch every retained transmission is genuinely unanswered.
    private var active: Set<UUID> = []

    convenience init(file: URL) { self.init(record: SavedRecord(file: file)) }

    init(record: SavedRecord) {
        self.record = record
        let data: Data?
        do { data = try record.read() } catch { document = nil; return }
        guard let data else {
            document = Document(version: 1, writes: [], unreadableBefore: nil, restarts: [:])
            return
        }
        if let saved = try? JSONDecoder().decode(Document.self, from: data), saved.version == 1 {
            document = saved
            return
        }
        // Set aside rather than discarded, and every earlier write counts as unknown. Copied, not moved:
        // until the fresh record replaces it, the unreadable one stays in place for the next launch.
        let now = Self.now
        do {
            try record.setAside(data, named: "publications-unreadable-\(Int(now)).json")
            let fresh = Document(version: 1, writes: [], unreadableBefore: now, restarts: [:])
            try record.write(JSONEncoder().encode(fresh))
            document = fresh
        } catch { document = nil }
    }

    private static var now: Double { Date().timeIntervalSince1970 * 1_000 }

    /// Whether a write for the media may still be applied by its server. Always true while the
    /// record cannot be read.
    func unresolved(account: AccountIdentity, itemID: String, episodeID: String?) -> Bool {
        guard let document else { return true }
        if let unreadable = document.unreadableBefore, (document.restarts[account.server] ?? 0) < unreadable { return true }
        return document.writes.contains { $0.account == account && $0.itemID == itemID && $0.episodeID == episodeID }
    }

    /// Whether an unresolved write holds back later progress of this media. Listening syncs do not.
    func holdsBack(account: AccountIdentity, itemID: String, episodeID: String?) -> Bool {
        guard let document else { return true }
        if let unreadable = document.unreadableBefore, (document.restarts[account.server] ?? 0) < unreadable { return true }
        return document.writes.contains { $0.account == account && $0.itemID == itemID && $0.episodeID == episodeID && !$0.isListening }
    }

    /// The account's listening sessions whose sync got no answer, as they were sent.
    func unansweredListening(account: AccountIdentity) -> [SentListening] {
        (document?.writes ?? []).filter { $0.account == account && !active.contains($0.id) }
            .flatMap { ($0.sessions ?? [:]).values.compactMap(SentListening.init(session:)) }
    }

    /// `holdsBack`, but only once the answer is unknown, not while a request is still running.
    /// Presentation only: `unresolved` continues to protect ordering during live transmissions.
    func unanswered(account: AccountIdentity, itemID: String, episodeID: String?) -> Bool {
        guard let document else { return true }
        if let unreadable = document.unreadableBefore, (document.restarts[account.server] ?? 0) < unreadable { return true }
        return document.writes.contains {
            $0.account == account && $0.itemID == itemID && $0.episodeID == episodeID && !active.contains($0.id) && !$0.isListening
        }
    }

    /// What waits for an account, for showing it.
    struct Waiting: Equatable {
        /// Titles of the account whose later progress is held back.
        var titles = 0
        /// Whether earlier writes of any title are unknown because the record could not be read.
        var unreadable = false
        /// Whether a restart of the account's server was asked for and not confirmed yet.
        var restartRequested = false
        var isEmpty: Bool { titles == 0 && !unreadable }
    }

    func waiting(account: AccountIdentity) -> Waiting {
        summary(account: account, excluding: [])
    }

    /// Recovery is actionable only after a transmission loses its answer, not while it is still sending.
    func unansweredWaiting(account: AccountIdentity) -> Waiting {
        summary(account: account, excluding: active)
    }

    private func summary(account: AccountIdentity, excluding excluded: Set<UUID>) -> Waiting {
        guard let document else { return Waiting(unreadable: true) }
        let titles = Set(document.writes.filter { $0.account == account && !excluded.contains($0.id) && !$0.isListening }.map { [$0.itemID, $0.episodeID ?? ""] }).count
        let unreadable = document.unreadableBefore.map { (document.restarts[account.server] ?? 0) < $0 } ?? false
        return Waiting(titles: titles, unreadable: unreadable, restartRequested: document.requests?[account.server] != nil)
    }

    /// Records that the owner is asked to restart the server now. Only the writes unresolved at
    /// this moment, and an unreadable record set aside before it, are resolved by confirming it.
    func requestRestart(server: String) throws {
        guard var next = document else { throw Failure.unreadable }
        let writes = next.writes.filter { $0.account.server == server }.map(\.id)
        next.requests = (next.requests ?? [:]).merging([server: RestartRequest(requestedAt: Self.now, writes: writes)]) { $1 }
        try save(next)
    }

    /// Records the owner's confirmation that the server restarted after the last request, which
    /// ended every handler of a write issued before that request. The time it is confirmed says
    /// nothing about when the restart happened, so later writes stay unresolved.
    func confirmRestart(server: String) throws {
        guard var next = document else { throw Failure.unreadable }
        guard let request = next.requests?[server] else { throw Failure.restartNotRequested }
        next.writes.removeAll { request.writes.contains($0.id) }
        next.restarts[server] = max(next.restarts[server] ?? 0, request.requestedAt)
        next.requests?[server] = nil
        try save(next)
    }

    /// Records each transmission of a write to the media's progress before it is sent, and
    /// resolves it once its outcome shows its handler is not running.
    func issuing(account: AccountIdentity, itemID: String, episodeID: String?) -> APIClient.IssuingHook {
        { request in
            let write = Write(id: UUID(), account: account, itemID: itemID, episodeID: episodeID, method: request.httpMethod ?? "GET",
                              path: request.url?.path ?? "", body: request.httpBody, issuedAt: Self.now)
            self.active.insert(write.id)
            do { try self.issue(write) }
            catch { self.active.remove(write.id); throw error }
            return { error in
                self.active.remove(write.id)
                if error.map(Self.settled(by:)) ?? true { try? self.resolve(write.id) }
                // Unknown outcomes (and failed durable resolution) remain visible for recovery.
                NotificationCenter.default.post(name: Self.changed, object: self)
            }
        }
    }

    /// Records a write about to be sent. Throws, and it must not be sent, when that fails or while
    /// a write that holds it back may still be applied: a late handler would replace it.
    func issue(_ write: Write) throws {
        guard var next = document else { throw Failure.unreadable }
        if let unreadable = next.unreadableBefore, (next.restarts[write.account.server] ?? 0) < unreadable { throw Failure.waiting }
        guard !next.writes.contains(where: { $0.holdsBack(write) }) else { throw Failure.waiting }
        next.writes.append(write)
        while true {
            do { return try save(next) } catch ListeningJournal.Failure.storageFull {
                // Without its oldest delivered sync only a discard of that title no longer waits for a restart.
                guard let oldest = next.writes.firstIndex(where: { $0.delivered == true }) else { throw ListeningJournal.Failure.storageFull }
                next.writes.remove(at: oldest)
            }
        }
    }

    /// Removes a write that was answered, or certainly never sent.
    func resolve(_ id: UUID) throws {
        guard var next = document else { throw Failure.unreadable }
        guard next.writes.contains(where: { $0.id == id }) else { return }
        next.writes.removeAll { $0.id == id }
        try save(next)
    }

    /// Keeps the record of unanswered listening syncs small, since each lost answer adds one until a restart is confirmed.
    /// A repeated sync is kept once. One whose sessions this device no longer holds was delivered since and is never sent
    /// again, so it needs no body, and one per title is enough. The newest is kept: a restart that ended it ended the rest.
    func settleListening(account: AccountIdentity, holding: (String) -> Bool) {
        guard var next = document else { return }
        var kept: [Write] = []
        for var write in next.writes.reversed() {
            if write.account == account, !active.contains(write.id), write.isListening {
                if let sessions = write.sessions, !sessions.keys.contains(where: holding) {
                    write = Write(id: write.id, account: account, itemID: write.itemID, episodeID: write.episodeID, method: write.method, path: write.path,
                                  body: nil, issuedAt: write.issuedAt, delivered: true)
                }
                if kept.contains(where: { !active.contains($0.id) && $0.concerns(write) && $0.delivered == write.delivered && $0.repeats(write) }) { continue }
            }
            kept.append(write)
        }
        kept.reverse()
        guard kept != next.writes else { return }
        next.writes = kept
        try? save(next)
    }

    /// A gateway answering for the server says nothing about the server's own handler.
    nonisolated static func settled(byStatus status: Int) -> Bool { ![408, 502, 503, 504].contains(status) }

    /// Whether a failed transmission's handler is certainly not running: something other than a
    /// gateway answered it, or it never left this device. Timeouts, lost connections and
    /// cancellations are unknown.
    nonisolated static func settled(by error: Error) -> Bool {
        if case APIError.http(let status) = error { return settled(byStatus: status) }
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .badURL, .unsupportedURL,
                .secureConnectionFailed, .appTransportSecurityRequiresSecureConnection].contains(error.code)
    }

    /// Posted on the main actor after the record changed.
    static let changed = Notification.Name("PublicationLedgerChanged")

    private func save(_ next: Document) throws {
        try record.write(JSONEncoder().encode(next))
        document = next
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}
