import SwiftUI

enum CatalogSort: String, CaseIterable {
    case title = "media.metadata.title", author = "media.metadata.authorName", authorLast = "media.metadata.authorNameLF"
    case year = "media.metadata.publishedYear", added = "addedAt", size, duration = "media.duration"
    case fileCreated = "birthtimeMs", fileModified = "mtimeMs", progress, started = "progress.createdAt", finished = "progress.finishedAt", random
    case podcastAuthor = "media.metadata.author", episodes = "media.numTracks"
    static func available(for mediaType: String, reads: Bool = false) -> [CatalogSort] {
        if mediaType == "podcast" { return [.title, .podcastAuthor, .added, .size, .episodes, .fileCreated, .fileModified, .random] }
        return allCases.filter { $0 != .podcastAuthor && $0 != .episodes && !(reads && $0 == .duration) }
    }
    func name(reads: Bool) -> String { reads && self == .progress ? "Reading progress" : name }
    private var name: String {
        switch self {
        case .title: return "Title"
        case .author: return "Author, first name"
        case .authorLast: return "Author, last name"
        case .year: return "Published year"
        case .added: return "Date added"
        case .size: return "File size"
        case .duration: return "Duration"
        case .fileCreated: return "File created"
        case .fileModified: return "File modified"
        case .progress: return "Listening progress"
        case .started: return "Date started"
        case .finished: return "Date finished"
        case .random: return "Random"
        case .podcastAuthor: return "Author"
        case .episodes: return "Number of episodes"
        }
    }
}

@MainActor final class CatalogStore: ObservableObject, Identifiable {
    struct Catalog {
        var items: [LibraryItem]
        var total: Int
        var loadingMore = false
        var pageError: String?
        var hasMore: Bool { items.count < total }
    }
    enum State {
        case loading
        case content(Catalog)
        case failed(String)
    }
    /// What Home shows of the library. Browsing it in another order or with a filter leaves this alone.
    struct Shelves {
        var continuing: [LibraryItem] = []
        /// Books with a saved place to read on from. One that is also being listened to appears in both.
        var reading: [LibraryItem] = []
        var recent: [LibraryItem] = []
        var finished: [LibraryItem] = []
        /// The first titles of the library, for a server that does not say what is new.
        var titles: [LibraryItem] = []
        var isEmpty: Bool { continuing.isEmpty && reading.isEmpty && recent.isEmpty && titles.isEmpty }
    }
    @Published private(set) var state: State = .loading
    @Published private(set) var shelves: Shelves?
    /// Why there are no shelves yet.
    @Published private(set) var shelvesError: String?
    @Published private(set) var user: CurrentUser?
    let api: APIClient
    /// The library's id, which outlives a rename.
    nonisolated let id: String
    @Published private(set) var library: Library
    /// Whether the library holds only ebooks, so nothing in it is listened to.
    var reads: Bool { LibraryKinds.shared.reads(library) }
    @Published private(set) var filter: String?
    @Published private(set) var sort: CatalogSort = .title
    @Published private(set) var descending = false
    /// Whether progress decides which titles are listed.
    var followsProgress: Bool { filter?.hasPrefix("progress.") == true }
    /// Whether the titles are to be listed again before the library is looked at.
    private var outdated = false
    private var page = 0
    private var generation = UUID()
    /// The account this catalog was made for. It asks nothing of any other, and changes for another never reach it.
    let owner: AccountIdentity?
    var owned: Bool { owner == api.signIn?.account }
    /// Account reads are numbered as they start, so one that is answered late cannot undo a newer one.
    private static var accountReads = 0
    static func startRead() -> Int { accountReads += 1; return accountReads }
    private var userRead = 0
    private var shelvesRead = 0
    /// Whether the shelves were ever asked for, how many answers are on their way, and whether something changed since.
    var shelvesAsked = false, shelvesPending = 0, shelvesOutdated = false
    /// One realtime refresh runs at a time. The next one waits, and a queued items reload is never downgraded.
    private var refreshing = false
    private var queuedRefresh: (event: NativeRealtime.Event, items: Bool)?
    /// Item updates (`nil` item for a removal) received while catalog requests were in flight, numbered in arrival order,
    /// so a response that predates a change cannot undo it.
    private var itemChanges: [(sequence: Int, id: String, item: LibraryItem?)] = []
    private var changeSequence = 0
    private var requestsInFlight = 0
    private var opened = false
    /// One budget for all libraries.
    private static let covers: NSCache<NSString, UIImage> = {
        let covers = NSCache<NSString, UIImage>()
        covers.countLimit = 200
        covers.totalCostLimit = 96 * 1024 * 1024
        return covers
    }()

    init(api: APIClient, library: Library, filter: String? = nil) {
        self.api = api
        self.library = library
        id = library.id
        owner = api.signIn?.account
        self.filter = filter
    }

    /// Follows a rename or a change of kind on the server.
    func update(_ latest: Library) { if latest != library { library = latest } }

    /// Lists the library the first time it is browsed.
    func open() async {
        guard !opened else { return }
        await reload()
    }

    func reload() async {
        guard owned else { return }
        opened = true
        let request = UUID(), read = Self.startRead()
        generation = request
        state = .loading
        let since = beginRequest(); defer { endRequest() }
        do {
            async let list = titles()
            let user = try await api.me()
            guard owned else { return }
            accept(user, read: read)
            let found = try await list
            guard generation == request, owned else { return }
            show(found, since: since)
        } catch {
            guard generation == request, owned else { return }
            state = .failed(ConnectionStore.recovery(for: error))
        }
    }

    private struct Listing {
        var items: [LibraryItem] = []
        var total = 0
        var page = -1
    }

    /// The listed titles again, at least the first page of them, so a refreshed library keeps its place.
    private func titles() async throws -> Listing {
        let request = generation
        var found = Listing(), seen = Set<String>(), restarts = 0
        while true {
            guard owned else { throw CancellationError() }
            let response = try await api.items(libraryID: library.id, page: found.page + 1, filter: filter, sort: sort.rawValue, descending: descending)
            guard generation == request else { throw CancellationError() }
            // A title that joins or leaves between two pages moves the ones after it to another page.
            if found.page >= 0, response.total != found.total {
                guard restarts < 3 else { throw URLError(.cannotParseResponse) }
                found = Listing(); seen = []; restarts += 1
                continue
            }
            let fresh = response.results.filter { seen.insert($0.id).inserted }
            found.items += fresh; found.total = response.total
            if !fresh.isEmpty || found.page < 0 { found.page += 1 }
            var loaded = 0
            if case .content(let content) = state { loaded = content.items.count }
            if fresh.isEmpty || found.items.count >= min(loaded, found.total) { return found }
        }
    }

    private func show(_ found: Listing, since: Int) {
        let listed = merged(found.items, since: since)
        let content = Catalog(items: listed.items, total: found.total - listed.removed)
        page = found.page; outdated = false
        LibraryKinds.shared.learn(library, from: content.items, complete: filter == nil && !content.hasMore)
        state = .content(content)
    }

    func loadMore() async {
        if outdated { await refreshIfOutdated(); return }
        guard owned, case .content(var catalog) = state, !catalog.loadingMore, catalog.hasMore else { return }
        let request = generation
        catalog.loadingMore = true
        catalog.pageError = nil
        state = .content(catalog)
        let since = beginRequest(); defer { endRequest() }
        do {
            let response = try await api.items(libraryID: library.id, page: page + 1, filter: filter, sort: sort.rawValue, descending: descending)
            guard generation == request, case .content(let latest) = state else { return }
            catalog = latest
            let existing = Set(catalog.items.map(\.id))
            let fresh = response.results.filter { !existing.contains($0.id) }
            let next = merged(fresh, since: since)
            catalog.items += next.items
            catalog.total = response.total - next.removed
            LibraryKinds.shared.learn(library, from: catalog.items, complete: filter == nil && !catalog.hasMore)
            if !fresh.isEmpty || !catalog.hasMore { page += 1 }
            if fresh.isEmpty && catalog.hasMore {
                catalog.pageError = NativeStrings.current("The server returned no more books. Refresh the library to try again.")
            }
        } catch {
            guard generation == request, case .content(let latest) = state else { return }
            catalog = latest
            catalog.pageError = ConnectionStore.recovery(for: error)
        }
        catalog.loadingMore = false
        state = .content(catalog)
    }

    func progress(of item: LibraryItem) -> MediaProgress? {
        user?.mediaProgress.first { $0.libraryItemId == item.id && $0.episodeId == item.recentEpisode?.id }
    }

    private func accept(_ account: CurrentUser, read: Int) {
        guard read > userRead else { return }
        userRead = read
        user = account
    }

    /// Takes the account as it is after a change made on this device. Shelves read before the change do not replace the
    /// ones on screen, and are asked for again.
    func applyProgress(_ account: CurrentUser) {
        guard owned, owner.map({ $0.userID == account.id }) ?? true else { return }
        let read = Self.startRead()
        accept(account, read: read)
        if shelvesPending > 0 { shelvesOutdated = true }
        if let shown = shelves { shelvesRead = read; shelves = withoutEnded(shown, for: account) }
        if followsProgress { outdate() }
    }

    /// `shelves` without the books that `account` has finished or given up.
    private func withoutEnded(_ shelves: Shelves, for account: CurrentUser) -> Shelves {
        var shelves = shelves
        shelves.continuing.removeAll { item in
            guard let progress = account.mediaProgress.first(where: { $0.libraryItemId == item.id && $0.episodeId == nil }) else { return false }
            return progress.isFinished == true || (progress.currentTime ?? 0) <= 0
        }
        shelves.reading.removeAll { item in
            guard let progress = account.mediaProgress.first(where: { $0.libraryItemId == item.id && $0.episodeId == nil }) else { return false }
            return progress.isFinished == true || (progress.ebookLocation ?? "").isEmpty && progress.readingFraction <= 0
        }
        return shelves
    }

    /// Lists the titles again once the library is looked at.
    func outdate() {
        guard case .content(var content) = state else { return }
        generation = UUID()
        outdated = true
        content.loadingMore = false
        state = .content(content)
    }

    /// Applies the user after a progress reset; Continue keeps items without progress
    /// otherwise, so the reset book or episode is removed explicitly.
    func discardProgress(_ user: CurrentUser, itemID: String, episodeID: String?) {
        applyProgress(user)
        shelves?.continuing.removeAll { $0.id == itemID && $0.recentEpisode?.id == episodeID }
        if episodeID == nil { shelves?.reading.removeAll { $0.id == itemID } }
    }

    func refreshIfOutdated() async {
        guard owned, outdated, case .content(var current) = state, !current.loadingMore else { return }
        let request = generation
        current.loadingMore = true; current.pageError = nil
        state = .content(current)
        let since = beginRequest(); defer { endRequest() }
        do {
            let found = try await titles()
            guard generation == request, owned else { return }
            show(found, since: since)
        } catch {
            guard generation == request, case .content(var content) = state else { return }
            content.loadingMore = false
            content.pageError = ConnectionStore.recovery(for: error)
            state = .content(content)
        }
    }

    /// Brings the shelves up to date. `account` is the answer to account read number `read`.
    func refreshShelves(for account: Result<CurrentUser, Error>, read: Int) async {
        let since = beginRequest(); defer { endRequest() }
        do {
            let user = try account.get()
            guard owned else { return }
            accept(user, read: read)
            let found = try await api.personalized(libraryID: library.id, limit: 50)
            var next = Shelves(continuing: shelf(found, "continue-listening"), reading: shelf(found, "continue-reading"),
                               recent: shelf(found, "recently-added"), finished: shelf(found, "recently-finished", "read-again", "listen-again"))
            var first: ItemsResponse?
            if next.recent.isEmpty || LibraryKinds.shared.unknown(library) {
                do { first = try await api.items(libraryID: library.id, page: 0) }
                catch { if next.isEmpty && next.finished.isEmpty { throw error } }
            }
            guard read > shelvesRead, owned else { return }
            if let first {
                LibraryKinds.shared.learn(library, from: first.results, complete: first.results.count >= first.total)
                if next.recent.isEmpty { next.titles = first.results }
            }
            next.continuing = merged(next.continuing, since: since).items
            next.reading = merged(next.reading, since: since).items
            next.recent = merged(next.recent, since: since).items
            next.finished = merged(next.finished, since: since).items
            next.titles = merged(next.titles, since: since).items
            shelvesRead = read
            // The first answer is shown even if something changed here since it was asked for.
            if userRead > read, let latest = self.user { next = withoutEnded(next, for: latest) }
            shelves = next
            shelvesError = nil
        } catch {
            // Shelves already on screen stay.
            guard read > shelvesRead, owned, shelves == nil else { return }
            shelvesError = ConnectionStore.recovery(for: error)
        }
    }

    private func shelf(_ shelves: [PersonalizedShelf], _ ids: String...) -> [LibraryItem] {
        var seen = Set<String>()
        return ids.flatMap { id in shelves.filter { $0.id == id }.flatMap(\.entities) }.filter { seen.insert($0.shelfID).inserted }
    }

    /// Whether `event` belongs to this catalog: received by the current sign-in of the account the catalog was loaded for.
    /// Screens opened from the catalog check it before acting on a change and again before publishing what they fetched.
    func owns(_ event: NativeRealtime.Event) -> Bool { event.isCurrent(on: api) && event.account == owner }

    /// Applies a change another client made to this catalog's account, keeping the visible catalog in place.
    func receive(_ event: NativeRealtime.Event) {
        guard owns(event) else { return }
        switch event.change {
        case .authenticated: refresh(items: true, for: event)
        case .progress, .user: refresh(items: followsProgress, for: event)
        case .itemsAdded(let libraries) where libraries.contains(library.id): refresh(items: true, for: event)
        case .itemsUpdated(let updated): change(updated.map { ($0.id, $0) }, for: event)
        case .itemRemoved(let id): change([(id, nil)], for: event)
        default: break
        }
    }

    private func change(_ changes: [(id: String, item: LibraryItem?)], for event: NativeRealtime.Event) {
        changeSequence += 1
        if requestsInFlight > 0 { itemChanges += changes.map { (changeSequence, $0.id, $0.item) } }
        if var next = shelves {
            next.continuing = merged(next.continuing, with: changes).items
            next.reading = merged(next.reading, with: changes).items
            next.recent = merged(next.recent, with: changes).items
            next.finished = merged(next.finished, with: changes).items
            next.titles = merged(next.titles, with: changes).items
            shelves = next
        }
        guard case .content(var content) = state else { return }
        let listed = merged(content.items, with: changes)
        content.items = listed.items
        content.total = max(content.total - listed.removed, 0)
        state = .content(content)
        // Pages are offsets into the server's list, so removing a listed book shifts every page not loaded yet.
        if listed.removed > 0 && content.hasMore { refresh(items: true, for: event) }
    }

    private func refresh(items: Bool, for event: NativeRealtime.Event) {
        guard opened else { return }
        guard !refreshing else {
            queuedRefresh = (event, items || queuedRefresh?.items == true)
            return
        }
        refreshing = true
        Task {
            await refreshNow(items: items, for: event)
            refreshing = false
            if let next = queuedRefresh { queuedRefresh = nil; refresh(items: next.items, for: next.event) }
        }
    }

    /// Reloading items supersedes page loading; a progress-only refresh leaves loaded and loading pages alone. A progress
    /// filter's membership follows progress, so `receive` reloads its items instead. During the first load there is no
    /// content to refresh, and that load may have read the server before the change, so it is superseded by a reload.
    private func refreshNow(items: Bool, for event: NativeRealtime.Event) async {
        guard owns(event) else { return }
        let reloadItems: Bool
        if case .loading = state { reloadItems = true } else { reloadItems = items }
        if reloadItems { generation = UUID() }
        let pages = generation, read = Self.startRead()
        defer {
            if reloadItems, generation == pages, case .content(var content) = state, content.loadingMore {
                content.loadingMore = false
                state = .content(content)
            }
        }
        let since = beginRequest(); defer { endRequest() }
        do {
            let user = try await api.me()
            guard owns(event) else { return }
            accept(user, read: read)
            guard reloadItems, generation == pages else { return }
            let found = try await titles()
            guard generation == pages, owns(event) else { return }
            show(found, since: since)
        } catch {
            guard reloadItems, generation == pages, owns(event) else { return }
            // A visible catalog stays usable and is listed again before its next page. One that this refresh superseded
            // while loading has nothing to show.
            if case .loading = state { state = .failed(ConnectionStore.recovery(for: error)) } else { outdated = true }
        }
    }

    private func beginRequest() -> Int { requestsInFlight += 1; return changeSequence }
    private func endRequest() {
        requestsInFlight -= 1
        if requestsInFlight == 0 { itemChanges.removeAll() }
    }

    /// `items` as a request that started at `sequence` should publish them, with every item change received since applied.
    private func merged(_ items: [LibraryItem], since sequence: Int) -> (items: [LibraryItem], removed: Int) {
        merged(items, with: itemChanges.filter { $0.sequence > sequence }.map { ($0.id, $0.item) })
    }

    private func merged(_ items: [LibraryItem], with changes: [(id: String, item: LibraryItem?)]) -> (items: [LibraryItem], removed: Int) {
        guard !changes.isEmpty else { return (items, 0) }
        var latest: [String: LibraryItem?] = [:]
        for change in changes { latest[change.id] = change.item }
        let result = items.compactMap { item -> LibraryItem? in
            guard var next = latest[item.id] ?? item else { return nil }
            // A shelf lists episodes, and a change to their podcast does not say which one a row stands for.
            next.recentEpisode = next.recentEpisode ?? item.recentEpisode
            return next
        }
        return (result, items.count - result.count)
    }

    private func coverKey(_ item: LibraryItem, _ maximumPixelDimension: Int) -> NSString {
        "\(owner?.server ?? "")|\(owner?.userID ?? "")|\(item.id):\(maximumPixelDimension)" as NSString
    }
    func loadedArtwork(for item: LibraryItem, maximumPixelDimension: Int) -> UIImage? {
        Self.covers.object(forKey: coverKey(item, maximumPixelDimension))
    }
    func artwork(for item: LibraryItem, maximumPixelDimension: Int = 640) async -> UIImage? {
        let key = coverKey(item, maximumPixelDimension)
        if let cached = Self.covers.object(forKey: key) { return cached }
        guard owned, let data = try? await api.coverData(itemID: item.id), let image = await ArtworkImage.decode(data, maximumPixelDimension: maximumPixelDimension),
              owned, !Task.isCancelled else { return nil }
        Self.covers.setObject(image, forKey: key, cost: ArtworkImage.memoryCost(image))
        return image
    }

    func changeSort(_ field: CatalogSort, descending: Bool) async {
        sort = field; self.descending = descending
        await reload()
    }
    func changeFilter(_ value: String?) async { filter = value; await reload() }
}
