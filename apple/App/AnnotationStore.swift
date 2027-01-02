import Foundation
import Combine

/// Keeps highlights, notes and page bookmarks on this device and trades changes with the server when it can be reached.
/// The newest edit of each one wins, wherever it was made.
@MainActor final class AnnotationStore: ObservableObject {
    struct Book: Equatable {
        let account: AccountIdentity
        let itemID: String
        let format: String
        var file = ""
    }
    private struct Entry: Codable, Equatable {
        let account: AccountIdentity
        let itemID: String
        var annotation: BookAnnotation
        var deleted = false
        /// What the server has yet to hear, named so an edit made while an earlier one is on its way is not taken for sent.
        var pending: UUID?
    }
    private struct Document: Codable { let version: Int; let entries: [Entry] }
    static var file: URL { ListeningSync.file.deletingLastPathComponent().appendingPathComponent("annotations.json") }
    @Published private(set) var error: String?
    @Published private var entries: [Entry] = []
    private let file: URL
    private var writable = true
    private var transfer: Task<Void, Never>?
    private var again = false
    /// Books to read from the server even though this device has nothing to tell.
    private var wanted: Set<String> = []
    /// Books the server will not take annotations for, such as one that does not know them. Theirs stay on this device.
    private var refused: Set<String> = []

    init(file: URL? = nil) {
        self.file = file ?? Self.file
        guard FileManager.default.fileExists(atPath: self.file.path) else { return }
        do {
            let document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: self.file))
            guard document.version == 1 else { throw CocoaError(.coderReadCorrupt) }
            entries = document.entries
        } catch { self.error = NativeStrings.current("Saved highlights could not be restored: {0}", error.localizedDescription); writable = false }
    }

    /// In the order of the book.
    func annotations(in book: Book) -> [BookAnnotation] {
        entries.filter { !$0.deleted && $0.account == book.account && $0.itemID == book.itemID && $0.annotation.format == book.format && $0.annotation.file == book.file }
            .map(\.annotation).sorted { ($0.fraction, $0.createdAt) < ($1.fraction, $1.createdAt) }
    }
    func save(_ annotation: BookAnnotation, in book: Book) { change(annotation, in: book, deleted: false) }
    func remove(_ annotation: BookAnnotation, in book: Book) { change(annotation, in: book, deleted: true) }
    private func change(_ annotation: BookAnnotation, in book: Book, deleted: Bool) {
        var next = entries, changed = annotation
        let index = next.firstIndex { $0.account == book.account && $0.itemID == book.itemID && $0.annotation.id == annotation.id }
        // A clock that was set back must not make this edit older than the one it replaces.
        changed.updatedAt = max(Date().timeIntervalSince1970 * 1000, (index.map { next[$0].annotation.updatedAt } ?? 0) + 1)
        if deleted { changed.text = ""; changed.note = "" }
        let entry = Entry(account: book.account, itemID: book.itemID, annotation: changed, deleted: deleted, pending: UUID())
        if let index { next[index] = entry } else { next.append(entry) }
        do { try write(next); error = nil } catch { self.error = NativeStrings.current("Your highlight could not be saved: {0}", error.localizedDescription) }
    }

    /// Sends what is waiting and, when a book is named, also fetches what other devices did to it.
    func sync(api: APIClient, itemID: String? = nil) {
        guard writable else { return }
        if let itemID { wanted.insert(itemID) }
        guard transfer == nil else { again = true; return }
        transfer = Task {
            defer {
                transfer = nil
                if again { again = false; sync(api: api) }
            }
            guard let account = try? await api.currentAccount() else { return }
            while let itemID = next(for: account) {
                wanted.remove(itemID)
                let sent = batch(account, itemID)
                do {
                    let answer = try await api.syncAnnotations(account: account, itemID: itemID, changes: sent.map { entry in
                        entry.deleted ? .removed(id: entry.annotation.id, updatedAt: entry.annotation.updatedAt) : .saved(entry.annotation)
                    })
                    try merge(answer, account: account, itemID: itemID, sent: Set(sent.compactMap(\.pending)))
                } catch APIError.http(let status) where (400..<500).contains(status) && status != 401 && status != 429 {
                    refused.insert(key(account, itemID))
                } catch { return }
            }
        }
    }
    /// Also asks again for books the server turned down before, since it may have been updated.
    func retry(api: APIClient) { refused = []; sync(api: api) }

    private func key(_ account: AccountIdentity, _ itemID: String) -> String { [account.server, account.userID, itemID].joined(separator: "\n") }
    private func next(for account: AccountIdentity) -> String? {
        wanted.first { !refused.contains(key(account, $0)) }
            ?? entries.first { $0.pending != nil && $0.account == account && !refused.contains(key(account, $0.itemID)) }?.itemID
    }
    /// Few enough to fit one request, however long their notes are.
    private func batch(_ account: AccountIdentity, _ itemID: String) -> [Entry] {
        var size = 0
        return Array(entries.filter { $0.pending != nil && $0.account == account && $0.itemID == itemID }.prefix(100).prefix { entry in
            defer { size += entry.annotation.location.utf8.count + entry.annotation.text.utf8.count + entry.annotation.note.utf8.count + 1024 }
            return size < 400_000
        })
    }
    private func merge(_ answer: BookAnnotations, account: AccountIdentity, itemID: String, sent: Set<UUID>) throws {
        var remote = Dictionary(answer.annotations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let removed = Set(answer.removed)
        var next = entries.compactMap { entry -> Entry? in
            guard entry.account == account, entry.itemID == itemID else { return entry }
            let current = remote.removeValue(forKey: entry.annotation.id)
            if let pending = entry.pending, !sent.contains(pending) { return entry }
            if let current { return Entry(account: account, itemID: itemID, annotation: current) }
            if entry.deleted || removed.contains(entry.annotation.id) { return nil }
            // A server restored from an older backup gets back what it lost, though not twice in a row.
            var lost = entry
            lost.pending = entry.pending == nil ? UUID() : nil
            return lost
        }
        next += answer.annotations.filter { remote[$0.id] != nil }.map { Entry(account: account, itemID: itemID, annotation: $0) }
        if next != entries { try write(next) }
    }
    private func write(_ next: [Entry]) throws {
        guard writable else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Document(version: 1, entries: next)).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        entries = next
    }
}
