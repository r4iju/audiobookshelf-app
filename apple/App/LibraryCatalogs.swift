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
    private var scheduled = false

    init(api: APIClient, libraries: [Library], browsed: String? = nil) {
        self.api = api
        browsedID = browsed
        update(libraries)
    }

    var browsed: CatalogStore? { all.first { $0.id == browsedID } }

    func browse(_ id: String) {
        guard let catalog = all.first(where: { $0.id == id }) else { return }
        visited.insert(id)
        if browsedID != id { browsedID = id }
        Task { await catalog.refreshIfOutdated() }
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
    func open() async { await refreshShelves(of: all.filter { !$0.shelvesAsked }) }

    func refreshShelves(of catalogs: [CatalogStore]) async {
        let catalogs = catalogs.filter(\.owned)
        guard !catalogs.isEmpty else { return }
        for catalog in catalogs { catalog.shelvesAsked = true; catalog.shelvesPending += 1; catalog.shelvesOutdated = false }
        let read = CatalogStore.startRead()
        let account: Result<CurrentUser, Error>
        do { account = .success(try await api.me()) } catch { account = .failure(error) }
        await withTaskGroup(of: Void.self) { group in
            for catalog in catalogs {
                group.addTask {
                    await catalog.refreshShelves(for: account, read: read)
                    await self.answered(by: catalog)
                }
            }
        }
    }

    private func answered(by catalog: CatalogStore) {
        catalog.shelvesPending -= 1
        refreshWaiting()
    }

    /// Reads shelves again because something changed. A library still being read is asked once more after its answer,
    /// and does not hold back the others.
    func refreshSoon(_ changed: [CatalogStore]) {
        changed.forEach { $0.shelvesOutdated = true }
        refreshWaiting()
    }

    private var waiting: [CatalogStore] { all.filter { $0.shelvesOutdated && $0.shelvesPending == 0 } }

    private func refreshWaiting() {
        guard !scheduled, !waiting.isEmpty else { return }
        scheduled = true
        Task {
            // Changes come in bursts, and libraries that answer together share the next read of the account.
            try? await Task.sleep(nanoseconds: 100_000_000)
            scheduled = false
            await refreshShelves(of: waiting)
        }
    }

    func receive(_ event: NativeRealtime.Event) {
        let owners = all.filter { $0.owns(event) }, changed: [CatalogStore]
        switch event.change {
        case .authenticated, .progress, .user: changed = owners
        case .itemsAdded(let libraries): changed = owners.filter { libraries.contains($0.id) }
        default: return owners.forEach { $0.receive(event) }
        }
        for catalog in changed {
            switch event.change {
            // The shelves bring the account's progress with them, so only a list that progress decides is read again.
            case .progress, .user: guard catalog.followsProgress else { continue }
            default: break
            }
            if catalog.id == browsedID || catalog.loading { catalog.receive(event) } else { catalog.outdate() }
        }
        refreshSoon(changed)
    }
}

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
    var loading: Bool { if case .loading = state { return true } else { return false } }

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
            // The server also lists a book that was only read among the ones to listen to, if it has audio. A long shelf
            // is cut, so the saved place counts too.
            let started = entry.progress.map { $0.ebookLocation?.isEmpty == false || $0.readingFraction > 0 } ?? false
            entry.reading = reading.contains(item.shelfID) || started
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
