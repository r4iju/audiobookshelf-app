import Combine
import SwiftUI

/// One catalog for each library of the account, shared by Home, Library and Search.
@MainActor final class LibraryCatalogs: ObservableObject {
    @Published private(set) var all: [CatalogStore] = []
    /// The library shown in Library.
    @Published private(set) var browsedID: String?
    /// Libraries whose pages stay open behind the browsed one, so each keeps its place.
    private(set) var visited = Set<String>()
    private let api: APIClient
    private var asked = Set<String>()
    /// Libraries whose shelves changed while a refresh was running, or nil when none is.
    private var queued: Set<String>?

    init(api: APIClient, libraries: [Library], browsed: String? = nil) {
        self.api = api
        browsedID = browsed
        update(libraries)
    }

    var browsed: CatalogStore? { all.first { $0.id == browsedID } }

    func browse(_ id: String) {
        guard all.contains(where: { $0.id == id }) else { return }
        visited.insert(id)
        if browsedID != id { browsedID = id }
    }

    /// Follows libraries that were added, renamed or taken away, and keeps what is loaded of the others.
    func update(_ libraries: [Library]) {
        let current = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let renamed = all.contains { catalog in libraries.contains { $0.id == catalog.id && $0 != catalog.library } }
        let next = libraries.map { library -> CatalogStore in
            guard let catalog = current[library.id] else { return CatalogStore(api: api, library: library) }
            catalog.update(library)
            return catalog
        }
        if renamed || next.map(ObjectIdentifier.init) != all.map(ObjectIdentifier.init) { all = next }
        visited.formIntersection(next.map(\.id))
        if let shown = browsed ?? next.first { browse(shown.id) } else { browsedID = nil }
    }

    /// Asks each library for its shelves the first time.
    func open() async {
        let new = all.filter { !asked.contains($0.id) }
        asked.formUnion(new.map(\.id))
        await refreshShelves(of: new)
    }

    /// Brings what is being read and listened to up to date. The server does not announce this device's own listening
    /// to it. A library that has yet to answer the first time is not asked again, and does not hold back the others.
    func refreshAnswered() async { await refreshShelves(of: all.filter(\.answered)) }

    func refreshShelves(of catalogs: [CatalogStore]) async {
        guard !catalogs.isEmpty else { return }
        let read = CatalogStore.startRead()
        let account: Result<CurrentUser, Error>
        do { account = .success(try await api.me()) } catch { account = .failure(error) }
        await withTaskGroup(of: Void.self) { group in
            for catalog in catalogs { group.addTask { await catalog.refreshShelves(for: account, read: read) } }
        }
    }

    func receive(_ event: NativeRealtime.Event) {
        switch event.change {
        // The shelves bring the account's progress with them, so only a list that progress decides is read again.
        case .progress, .user: all.filter(\.followsProgress).forEach { $0.receive(event) }
        default: all.forEach { $0.receive(event) }
        }
        switch event.change {
        case .authenticated, .progress, .user: refresh(Set(all.map(\.id)), for: event)
        case .itemsAdded(let libraries): refresh(Set(libraries), for: event)
        default: break
        }
    }

    /// Changes can arrive faster than the server answers, so the ones that come during a refresh share the next.
    private func refresh(_ libraries: Set<String>, for event: NativeRealtime.Event) {
        guard queued == nil else { queued?.formUnion(libraries); return }
        queued = []
        Task {
            await refreshShelves(of: all.filter { libraries.contains($0.id) && $0.owns(event) })
            let next = queued ?? []
            queued = nil
            if !next.isEmpty { refresh(next, for: event) }
        }
    }
}

/// What Home shows, gathered from all libraries.
@MainActor final class HomeShelves: ObservableObject {
    private let catalogs: LibraryCatalogs
    private var changes: AnyCancellable?
    @Published private var patient = true

    init(_ catalogs: LibraryCatalogs) {
        self.catalogs = catalogs
        changes = catalogs.$all.map { Publishers.MergeMany($0.map(\.objectWillChange)) }.switchToLatest()
            .sink { [weak self] _ in self?.objectWillChange.send() }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            self?.patient = false
        }
    }

    /// Waits for every library, so the shelves do not rearrange while they fill, but not long for a slow one.
    var ready: Bool { catalogs.all.allSatisfy(\.answered) || !patient && catalogs.all.contains(where: \.answered) }

    var continuing: [ShelfEntry] { catalogs.all.flatMap(\.continuing).latestFirst }

    var finished: [ShelfEntry] {
        catalogs.all.flatMap { catalog in (catalog.shelves?.finished ?? []).map(catalog.entry) }.latestFirst
    }

    /// The newest title, offered when nothing has been started.
    var opener: ShelfEntry? {
        guard continuing.isEmpty else { return nil }
        return catalogs.all.compactMap { catalog in catalog.shelves?.recent.first.map(catalog.entry) }
            .max { ($0.item.addedAt ?? 0) < ($1.item.addedAt ?? 0) }
    }

    /// What is new in a library. A server without that shelf shows the first titles of the library.
    func newest(in catalog: CatalogStore) -> (title: String, entries: [ShelfEntry]) {
        guard let shelves = catalog.shelves else { return ("", []) }
        if shelves.recent.isEmpty { return ("From your library", shelves.titles.map(catalog.entry)) }
        let offered = opener?.id
        return ("Recently added", shelves.recent.map(catalog.entry).filter { $0.id != offered })
    }

    var isEmpty: Bool { catalogs.all.allSatisfy { $0.shelves?.isEmpty == true } }
}

/// A title on a shelf, with the library it belongs to.
struct ShelfEntry: Identifiable {
    let item: LibraryItem
    let catalog: CatalogStore
    let progress: MediaProgress?
    var listening = false
    var reading = false
    var id: String { catalog.id + ":" + item.shelfID }
}

extension CatalogStore {
    /// Whether the library has said what is on its shelves, or that it cannot.
    var answered: Bool { shelves != nil || shelvesError != nil }

    func entry(_ item: LibraryItem) -> ShelfEntry { ShelfEntry(item: item, catalog: self, progress: progress(of: item)) }

    /// What is being read and listened to here. A book with both is one entry.
    var continuing: [ShelfEntry] {
        guard let shelves else { return [] }
        let listening = Set(shelves.continuing.map(\.shelfID)), reading = Set(shelves.reading.map(\.shelfID))
        let unheard = shelves.reading.filter { !listening.contains($0.shelfID) }
        return (shelves.continuing + unheard).map { item in
            var entry = entry(item)
            entry.reading = reading.contains(item.shelfID)
            // The server also lists a book that was only read among the ones to listen to, if it has audio.
            entry.listening = listening.contains(item.shelfID) && (!entry.reading || (entry.progress?.currentTime ?? 0) > 0)
            return entry
        }
    }
}

extension Array where Element == ShelfEntry {
    /// The entries used last come first. Ones without a known time keep their order at the end.
    var latestFirst: [ShelfEntry] {
        enumerated().sorted { first, second in
            let times = (first.element.progress?.lastUpdate ?? 0, second.element.progress?.lastUpdate ?? 0)
            return times.0 == times.1 ? first.offset < second.offset : times.0 > times.1
        }.map(\.element)
    }
}

extension LibraryItem {
    /// A shelf can hold several episodes of one podcast, each of them an entry of its own.
    var shelfID: String { recentEpisode.map { id + ":" + $0.id } ?? id }
    var shelfTitle: String { recentEpisode?.title ?? title }
    var shelfSubtitle: String { recentEpisode == nil ? author : title }
}
