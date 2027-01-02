import Combine
import SwiftUI

/// One catalog for each library of the account, shared by Home, Library and Search so they always show the same state.
@MainActor final class LibraryCatalogs: ObservableObject {
    @Published private(set) var all: [CatalogStore] = []
    /// The library shown in Library.
    @Published private(set) var browsedID: String?
    /// Libraries whose pages stay open behind the browsed one, so each keeps its place.
    private(set) var visited = Set<String>()
    private let api: APIClient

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
        let next = libraries.map { library -> CatalogStore in
            guard let catalog = current[library.id] else { return CatalogStore(api: api, library: library) }
            catalog.update(library)
            return catalog
        }
        if next.map(ObjectIdentifier.init) != all.map(ObjectIdentifier.init) { all = next }
        visited.formIntersection(next.map(\.id))
        if let shown = browsed ?? next.first { browse(shown.id) } else { browsedID = nil }
    }

    func open() async {
        await each { await $0.open() }
    }

    func reload() async {
        await each { await $0.reload() }
    }

    /// Brings what is being read and listened to up to date. The server does not announce this device's own listening to it.
    func refreshShelves() async {
        guard let account = try? await api.me() else { return }
        await each { await $0.refreshShelves(for: account) }
    }

    func receive(_ event: NativeRealtime.Event) { all.forEach { $0.receive(event) } }

    private func each(_ work: @escaping @MainActor (CatalogStore) async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            for catalog in all { group.addTask { await work(catalog) } }
        }
    }
}

/// What Home shows, gathered from all libraries.
@MainActor final class HomeShelves: ObservableObject {
    private let catalogs: LibraryCatalogs
    private var changes: AnyCancellable?

    init(_ catalogs: LibraryCatalogs) {
        self.catalogs = catalogs
        changes = catalogs.$all.map { Publishers.MergeMany($0.map(\.objectWillChange)) }.switchToLatest()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// Whether every library has answered, so the shelves do not rearrange while they fill.
    var ready: Bool {
        catalogs.all.allSatisfy { catalog in
            if case .failed = catalog.state { return true }
            return catalog.latest != nil
        }
    }

    var continuing: [ShelfEntry] { catalogs.all.flatMap(\.continuing).latestFirst }

    var finished: [ShelfEntry] {
        catalogs.all.flatMap { catalog in (catalog.latest?.finished ?? []).map(catalog.entry) }.latestFirst
    }

    /// The newest title, offered when nothing has been started.
    var opener: ShelfEntry? {
        guard continuing.isEmpty else { return nil }
        return catalogs.all.compactMap { catalog in catalog.latest?.recent.first.map(catalog.entry) }
            .max { ($0.item.addedAt ?? 0) < ($1.item.addedAt ?? 0) }
    }

    /// What is new in a library. A server without that shelf shows the first titles of the library.
    func newest(in catalog: CatalogStore) -> (title: String, entries: [ShelfEntry]) {
        guard let content = catalog.latest else { return ("", []) }
        if content.recent.isEmpty { return ("From your library", content.items.prefix(12).map(catalog.entry)) }
        let offered = opener?.id
        return ("Recently added", content.recent.map(catalog.entry).filter { $0.id != offered })
    }

    var isEmpty: Bool { catalogs.all.allSatisfy { catalog in catalog.latest.map { $0.items.isEmpty && $0.continuing.isEmpty && !$0.hasMore && catalog.filter == nil } ?? false } }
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
    func entry(_ item: LibraryItem) -> ShelfEntry {
        ShelfEntry(item: item, catalog: self, progress: latest?.progress(of: item))
    }

    /// What is being read and listened to here. A book with both is one entry.
    var continuing: [ShelfEntry] {
        guard let latest else { return [] }
        let listening = Set(latest.continuing.map(\.shelfID)), reading = Set(latest.reading.map(\.shelfID))
        let unheard = latest.reading.filter { !listening.contains($0.shelfID) }
        return (latest.continuing + unheard).map { item in
            var entry = entry(item)
            entry.listening = listening.contains(item.shelfID)
            entry.reading = reading.contains(item.shelfID)
            return entry
        }
    }
}

extension CatalogStore.Catalog {
    func progress(of item: LibraryItem) -> MediaProgress? {
        user.mediaProgress.first { $0.libraryItemId == item.id && $0.episodeId == item.recentEpisode?.id }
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
