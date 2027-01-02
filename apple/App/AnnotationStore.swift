import Foundation
import Combine

/// Keeps highlights, notes and page bookmarks on this device and trades changes with the server when it can be reached.
/// Where two devices changed the same one, each keeps what only it changed, and nothing that was written is dropped.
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
        /// Whether the server has yet to confirm this version.
        var pending = false
        /// Earlier states that the server had or may have had. They tell what was changed here from what was changed elsewhere.
        var earlier: [BookAnnotation] = []
        /// The one that took this one's place. It has to be safe on the server before this one goes.
        var successor: String?
        var place: Place { .init(account: account, itemID: itemID) }
        var version: String { annotation.versions.last ?? "" }
        static func settled(_ annotation: BookAnnotation, at place: Place) -> Entry { Entry(account: place.account, itemID: place.itemID, annotation: annotation) }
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
    /// Versions the server turned down for what they hold, and why. They stay on this device.
    @Published private var declined: [String: String] = [:]
    /// The ones of these not to be sent again yet, so they do not keep others from going up.
    private var resting: Set<String> = []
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
    func save(_ annotation: BookAnnotation, replacing old: [BookAnnotation] = [], in book: Book) { change([annotation], removing: old, for: annotation.id, in: book) }
    func remove(_ annotations: [BookAnnotation], in book: Book) { change([], removing: annotations, in: book) }
    /// Why something marked in a book is only on this device, if the server turned it down.
    func rejection(in book: Book) -> String? { entries.lazy.filter { $0.place == book.place }.filter(\.pending).compactMap { self.declined[$0.version] }.first }
    private func change(_ saved: [BookAnnotation], removing removed: [BookAnnotation], for successor: String? = nil, in book: Book) {
        var next = entries
        for (annotation, deleted) in saved.map({ ($0, false) }) + removed.map({ ($0, true) }) {
            let index = next.firstIndex { $0.place == book.place && $0.annotation.id == annotation.id }, before = index.map { next[$0] }
            var entry = Entry(account: book.account, itemID: book.itemID, annotation: annotation, deleted: deleted, pending: true, earlier: before.map { $0.pending ? $0.earlier : $0.earlier + [$0.annotation] } ?? [], successor: deleted ? successor : nil)
            entry.annotation.versions = (before?.annotation.versions ?? []).adding(.version())
            if let index { next[index] = entry } else { next.append(entry) }
        }
        if let successor {
            let gone = Set(removed.map(\.id))
            for index in next.indices where next[index].place == book.place && next[index].successor.map(gone.contains) == true { next[index].successor = successor }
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
            var failed: Set<Place> = []
            defer { wanted.formUnion(failed) }
            while let place = next(for: account, except: failed) {
                wanted.remove(place)
                let sent = batch(place)
                do {
                    try note(sent)
                    let answer = try await api.syncAnnotations(account: account, itemID: place.itemID, changes: sent.map { $0.deleted ? .removed($0.annotation) : .saved($0.annotation) })
                    try merge(answer, place: place)
                } catch let failure as APIError where failure.turnsDown && !sent.isEmpty {
                    wanted.insert(place)
                    if sent.count > 1 { singly.insert(place); continue }
                    singly.remove(place)
                    for change in sent.map(\.version) { resting.insert(change); declined[change] = NativeStrings.current("Your highlight could not be saved: {0}", failure.localizedDescription) }
                } catch APIError.http(let status) where (400..<500).contains(status) && status != 401 && status != 429 {
                    refused.insert(place)
                } catch { failed.insert(place) }
            }
        }
    }
    /// For when the server can be reached again. Other devices may have changed the open book, and a server that turned something down may have been updated.
    func retry(api: APIClient) { refused = []; resting = []; singly = []; wanted.formUnion(opened); sync(api: api) }
    func open(_ book: Book, api: APIClient) { opened.insert(book.place); sync(api: api, place: book.place) }
    func close(_ book: Book) { opened.remove(book.place) }

    private func next(for account: AccountIdentity, except failed: Set<Place>) -> Place? {
        let passed = refused.union(failed)
        return wanted.first { $0.account == account && !passed.contains($0) }
            ?? entries.first { $0.account == account && !passed.contains($0.place) && waits($0) }?.place
    }
    private func waits(_ entry: Entry) -> Bool {
        guard entry.pending, !resting.contains(entry.version) else { return false }
        return entry.successor == nil || !entries.contains { $0.annotation.id == entry.successor && $0.place == entry.place && $0.pending }
    }
    /// Few enough to fit one request, however long their notes are.
    private func batch(_ place: Place) -> [Entry] {
        var size = 0
        return Array(entries.filter { waits($0) && $0.place == place }.prefix(singly.contains(place) ? 1 : 100).prefix { entry in
            defer { size += entry.annotation.location.utf8.count + entry.annotation.text.utf8.count + entry.annotation.note.utf8.count + 1024 }
            return size < 400_000
        })
    }
    private func note(_ sent: [Entry]) throws {
        let changes = Set(sent.map(\.version))
        let next = entries.map { entry -> Entry in
            guard changes.contains(entry.version), entry.earlier.last != entry.annotation else { return entry }
            var noted = entry
            noted.earlier.append(entry.annotation)
            return noted
        }
        if next != entries { try write(next) }
    }
    /// Brings this device in line with the server. What it changed itself stays pending, on top of what the server has now.
    private func merge(_ answer: BookAnnotations, place: Place) throws {
        var remote = Dictionary(answer.annotations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), renamed: [String: String] = [:]
        let removed = Dictionary(answer.removed.map { ($0.id, $0.versions) }, uniquingKeysWith: { first, _ in first })
        var next = entries.compactMap { entry -> Entry? in
            guard entry.place == place else { return entry }
            let mine = entry.annotation, current = remote.removeValue(forKey: mine.id)
            guard let versions = current?.versions ?? removed[mine.id], let latest = versions.last else {
                // The server never had it, or lost it to an older backup.
                var unknown = entry
                unknown.pending = true
                return unknown
            }
            func replaced(by current: BookAnnotation) -> Entry {
                var next = Entry.settled(current, at: place)
                next.earlier = Array((entry.pending ? entry.earlier : entry.earlier + [mine]).filter { $0.versions != current.versions }.suffix(4))
                return next
            }
            func renewed() -> Entry {
                var next = Entry.settled(mine.renewed(), at: place)
                next.pending = true; next.annotation.versions = [.version()]
                renamed[mine.id] = next.annotation.id
                return next
            }
            if versions.contains(entry.version) { return current.map(replaced) }
            /// The latest state this device had that whoever changed it since has seen.
            let seen = versions.reversed().lazy.compactMap { version in entry.earlier.last { $0.versions.last == version } }.first
            guard let current else {
                // Whoever removed it may not have seen what it is now.
                let unseen = seen.map { !mine.note.isEmpty && mine.note != $0.note || mine.location != $0.location } ?? true
                return unseen && !entry.deleted ? renewed() : nil
            }
            var kept = replaced(by: current)
            kept.earlier.append(current)
            kept.annotation = mine; kept.pending = true; kept.deleted = entry.deleted; kept.successor = entry.successor
            if mine.versions.contains(latest) { return kept }
            if entry.deleted {
                guard [mine.note, seen?.note ?? "", ""].contains(current.note), [mine.location, seen?.location].contains(current.location) else { return replaced(by: current) }
            } else if ![mine.location, seen?.location].contains(current.location), mine.location != seen?.location {
                // Two devices made different passages of it, and both stay.
                remote[mine.id] = current
                return renewed()
            } else {
                kept.annotation = mine.merged(from: seen, onto: current)
                if kept.annotation == current { return replaced(by: current) }
            }
            kept.annotation.versions = (mine.versions.filter { !versions.contains($0) } + versions).adding(.version())
            return kept
        }
        for index in next.indices where next[index].place == place { if let name = next[index].successor.flatMap({ renamed[$0] }) { next[index].successor = name } }
        next += answer.annotations.filter { remote[$0.id] != nil }.map { .settled($0, at: place) }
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
private extension String { static func version() -> String { UUID().uuidString.lowercased() } }
private extension Array where Element == String {
    /// No more than the server takes. The ones left out are long gone from every other device.
    func adding(_ version: String) -> [String] { suffix(99) + [version] }
}
extension BookAnnotation {
    /// What was changed here since `seen`, on top of what another device made of that meanwhile.
    func merged(from seen: BookAnnotation?, onto current: BookAnnotation) -> BookAnnotation {
        var next = current
        if color != seen?.color { next.color = color }
        if location != seen?.location { next.location = location; next.fraction = fraction; next.chapter = chapter; next.text = text }
        let before = seen?.note ?? ""
        if current.note == before { next.note = note }
        else if note != before, !note.isEmpty {
            func holds(_ whole: String, _ part: String) -> Bool { "\n\n\(whole)\n\n".contains("\n\n\(part)\n\n") }
            next.note = holds(current.note, note) ? current.note : holds(note, current.note) ? note : current.note + "\n\n" + note
        }
        return next
    }
}
