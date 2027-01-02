import Foundation
import Combine

/// Keeps highlights, notes and page bookmarks on this device and trades changes with the server when it can be reached.
/// The newest edit of each one wins, wherever it was made, and so does the newest note.
@MainActor final class AnnotationStore: ObservableObject {
    struct Book: Equatable {
        let account: AccountIdentity
        let itemID: String
        let format: String
        var file = ""
        var place: Place { .init(account: account, itemID: itemID) }
    }
    struct Place: Hashable { let account: AccountIdentity; let itemID: String }
    private struct Entry: Codable, Equatable {
        let account: AccountIdentity
        let itemID: String
        var annotation: BookAnnotation
        var deleted = false
        /// What the server has yet to hear, named so an edit made while an earlier one is on its way is not taken for sent.
        var pending: UUID?
        var place: Place { .init(account: account, itemID: itemID) }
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
    private var wanted: Set<Place> = []
    /// Books being read, which are wanted again each time the connection comes back.
    private var opened: Set<Place> = []
    /// Books the server will not take annotations for, such as one that does not know them. Theirs stay on this device.
    private var refused: Set<Place> = []
    /// Changes the server turned down for what they hold. They stay on this device and no longer keep others from going up.
    private var declined: Set<UUID> = []
    /// Books whose changes go up one at a time, to find the one the server turns down.
    private var singly: Set<Place> = []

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
    /// Saves one and removes the ones it replaces, all or nothing.
    func save(_ annotation: BookAnnotation, replacing old: [BookAnnotation] = [], in book: Book) { change([(annotation, false)] + old.map { ($0, true) }, in: book) }
    func remove(_ annotations: [BookAnnotation], in book: Book) { change(annotations.map { ($0, true) }, in: book) }
    private func change(_ changes: [(annotation: BookAnnotation, deleted: Bool)], in book: Book) {
        var next = entries
        for (annotation, deleted) in changes {
            var changed = annotation
            let index = next.firstIndex { $0.place == book.place && $0.annotation.id == annotation.id }, before = index.map { next[$0].annotation }
            // A clock that was set back must not make this edit older than the one it replaces.
            changed.updatedAt = max(Date().timeIntervalSince1970 * 1000, (before?.updatedAt ?? 0) + 1)
            if changed.note != before?.note ?? "" { changed.notedAt = changed.updatedAt }
            if deleted { changed.text = ""; changed.note = "" }
            let entry = Entry(account: book.account, itemID: book.itemID, annotation: changed, deleted: deleted, pending: UUID())
            if let index { next[index] = entry } else { next.append(entry) }
        }
        do { try write(next); error = nil } catch { self.error = NativeStrings.current("Your highlight could not be saved: {0}", error.localizedDescription) }
    }

    /// Sends what is waiting and, when a book is named, also fetches what other devices did to it.
    func sync(api: APIClient, place: Place? = nil) {
        guard writable else { return }
        if let place { wanted.insert(place) }
        guard transfer == nil else { again = true; return }
        transfer = Task {
            defer {
                transfer = nil
                if again { again = false; sync(api: api) }
            }
            guard let account = try? await api.currentAccount() else { return }
            while let place = next(for: account) {
                wanted.remove(place)
                let sent = batch(place)
                do {
                    let answer = try await api.syncAnnotations(account: account, itemID: place.itemID, changes: sent.map { entry in
                        entry.deleted ? .removed(id: entry.annotation.id, updatedAt: entry.annotation.updatedAt) : .saved(entry.annotation)
                    })
                    try merge(answer, place: place, sent: Set(sent.compactMap(\.pending)))
                } catch let failure as APIError where failure.turnsDown && !sent.isEmpty {
                    wanted.insert(place)
                    if sent.count > 1 { singly.insert(place); continue }
                    singly.remove(place); declined.formUnion(sent.compactMap(\.pending))
                    error = NativeStrings.current("Your highlight could not be saved: {0}", failure.localizedDescription)
                } catch APIError.http(let status) where (400..<500).contains(status) && status != 401 && status != 429 {
                    refused.insert(place)
                } catch { wanted.insert(place); return }
            }
        }
    }
    /// For when the server can be reached again. Other devices may have changed the open book, and a server that turned something down may have been updated.
    func retry(api: APIClient) { refused = []; declined = []; singly = []; wanted.formUnion(opened); sync(api: api) }
    func open(_ book: Book, api: APIClient) { opened.insert(book.place); sync(api: api, place: book.place) }
    func close(_ book: Book) { opened.remove(book.place) }

    private func next(for account: AccountIdentity) -> Place? {
        wanted.first { $0.account == account && !refused.contains($0) }
            ?? entries.first { waits($0) && $0.account == account && !refused.contains($0.place) }?.place
    }
    private func waits(_ entry: Entry) -> Bool { entry.pending.map { !declined.contains($0) } ?? false }
    /// Few enough to fit one request, however long their notes are.
    private func batch(_ place: Place) -> [Entry] {
        var size = 0
        return Array(entries.filter { waits($0) && $0.place == place }.prefix(singly.contains(place) ? 1 : 100).prefix { entry in
            defer { size += entry.annotation.location.utf8.count + entry.annotation.text.utf8.count + entry.annotation.note.utf8.count + 1024 }
            return size < 400_000
        })
    }
    private func merge(_ answer: BookAnnotations, place: Place, sent: Set<UUID>) throws {
        var remote = Dictionary(answer.annotations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let removed = Set(answer.removed)
        var next = entries.compactMap { entry -> Entry? in
            guard entry.place == place else { return entry }
            let current = remote.removeValue(forKey: entry.annotation.id)
            if let pending = entry.pending, !sent.contains(pending) { return entry }
            // A server restored from an older backup gets back what it lost, though not twice in a row.
            var lost = entry
            lost.pending = entry.pending == nil ? UUID() : nil
            if let current { return entry.pending == nil && entry.annotation.updatedAt > current.updatedAt ? lost : Entry(account: place.account, itemID: place.itemID, annotation: current) }
            return entry.deleted || removed.contains(entry.annotation.id) ? nil : lost
        }
        next += answer.annotations.filter { remote[$0.id] != nil }.map { Entry(account: place.account, itemID: place.itemID, annotation: $0) }
        if next != entries { try write(next) }
    }
    private func write(_ next: [Entry]) throws {
        guard writable else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Document(version: 1, entries: next)).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        entries = next
    }
}

private extension APIError {
    /// Whether what was sent is at fault, and not the server or the sign-in.
    var turnsDown: Bool { if case .http(let status) = self { return status == 400 || status == 413 } else { return false } }
}
