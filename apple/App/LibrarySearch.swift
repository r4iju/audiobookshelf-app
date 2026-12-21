import SwiftUI
import UIKit

@MainActor final class LibrarySearchStore: ObservableObject {
    enum State { case idle, loading, results(SearchResponse), failed(String) }
    @Published private(set) var state: State = .idle
    @Published var presented = false
    @Published var query = "" { didSet { schedule() } }
    private var pending: Task<Void, Never>?
    private var generation = UUID()
    private var limit = 12
    @Published private(set) var catalog: CatalogStore
    init(catalog: CatalogStore) { self.catalog = catalog }

    func select(catalog: CatalogStore) {
        guard self.catalog.library.id != catalog.library.id else { return }
        cancelPending()
        generation = UUID()
        self.catalog = catalog
        presented = false
        query = ""
        state = .idle
    }
    func cancelPending() { pending?.cancel() }
    func submit() { pending?.cancel(); pending = Task { await search() } }
    private func schedule() {
        pending?.cancel()
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            generation = UUID()
            state = .idle
            return
        }
        pending = Task {
            do { try await Task.sleep(nanoseconds: 350_000_000) }
            catch { return }
            await search()
        }
    }

    func search(more: Bool = false) async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = UUID()
        generation = request
        guard !text.isEmpty else { state = .idle; return }
        limit = more ? limit + 12 : 12
        state = .loading
        do {
            let result = try await catalog.api.search(libraryID: catalog.library.id, query: text, limit: limit)
            guard generation == request else { return }
            state = .results(result)
        } catch { if generation == request { state = .failed(ConnectionStore.recovery(for: error)) } }
    }
    func canShowMore(_ response: SearchResponse) -> Bool { response.items.count >= limit || (response.episodes ?? []).count >= limit }
}

struct LibrarySearch: View {
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.bookFold) private var fold
    @ObservedObject var search: LibrarySearchStore
    var shellOwnsSearch = false
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        systemSearch.onDisappear(perform: search.cancelPending)
    }
    @ViewBuilder private var systemSearch: some View {
        if shellOwnsSearch {
            if #available(iOS 17, *) {
                results.navigationBarHidden(search.presented)
                    .overlay(alignment: .bottomTrailing) {
                        if search.presented {
                            // In a book the system search field occupies only the facing page.
                            LinearGradient(stops: [
                                .init(color: appearance.background.opacity(0), location: 0),
                                .init(color: appearance.background, location: 0.2)
                            ], startPoint: .top, endPoint: .bottom)
                            .frame(width: fold?.trailing, height: searchClearance)
                            .ignoresSafeArea(.container, edges: .bottom)
                            .allowsHitTesting(false)
                        }
                    }
                    .contentMargins(.top, 0, for: .scrollContent)
                    .contentMargins(.bottom, search.presented ? searchClearance : nil, for: .scrollContent)
            } else { results }
        } else if #available(iOS 15, *) {
            results.searchable(text: $search.query, placement: .navigationBarDrawer(displayMode: .always), prompt: l10n("Books, podcasts, authors, series…"))
                .onSubmit(of: .search, submit)
        } else {
            results.background(LegacyNavigationSearch(query: $search.query, prompt: l10n("Books, podcasts, authors, series…"), submit: submit).frame(width: 0, height: 0))
        }
    }
    private var results: some View {
        ShelfList {
            Section {
                switch search.state {
                case .idle:
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l10n("Find your next listen.")).font(.headline)
                        Text(l10n("Books, podcasts, authors, series…")).foregroundColor(ShelfStyle.secondaryText)
                    }.padding(.vertical, 6)
                case .loading:
                    ProgressView(l10n("Searching your library…")).padding(.vertical, 24).frame(maxWidth: .infinity)
                case .failed(let error):
                    RecoveryCard(message: error, retry: submit)
                case .results(let results):
                    if results.isEmpty {
                        if shortSearch {
                            Text(l10n("No results. Try another title, author, or series."))
                                .font(.headline).fixedSize(horizontal: false, vertical: true)
                        } else {
                            VStack(spacing: 14) {
                                Image(systemName: "magnifyingglass").font(.title).foregroundColor(ShelfStyle.accent).accessibilityHidden(true)
                                Text(l10n("No results. Try another title, author, or series."))
                                    .font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                                Button(l10n("Clear")) { search.query = "" }.nativeGlassButton()
                            }.frame(maxWidth: .infinity).padding(.vertical)
                        }
                    }
                }
            }
            if case .results(let results) = search.state {
                if !results.items.isEmpty {
                    Section(header: itemHeading) {
                        ForEach(results.items) { item in
                            NavigationLink(destination: BookDetails(item: item, catalog: search.catalog, progress: nil)) {
                                if search.presented {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                                        if !item.author.isEmpty { Text(item.author).font(.caption).foregroundColor(ShelfStyle.secondaryText) }
                                    }
                                } else {
                                    BookCard(item: item, catalog: search.catalog, listLayout: true)
                                }
                            }.accessibilityIdentifier("search-\(item.id)")
                        }
                    }
                }
                if !(results.episodes ?? []).isEmpty {
                    Section(header: Text(l10n("Episodes")).foregroundColor(ShelfStyle.secondaryText)) {
                        ForEach(results.episodes ?? []) { result in
                            if let episode = result.libraryItem.recentEpisode {
                                NavigationLink(destination: BookDetails(item: result.libraryItem, catalog: search.catalog, progress: nil, episode: episode)) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(episode.title).font(.headline).foregroundColor(.primary)
                                        Text(result.libraryItem.title).font(.subheadline).foregroundColor(ShelfStyle.secondaryText)
                                        if let duration = episode.duration { Text(ShelfTime.describe(duration)).font(.caption).foregroundColor(ShelfStyle.secondaryText) }
                                    }.padding(.vertical, 4)
                                }.accessibilityIdentifier("search-episode-\(episode.id)")
                            }
                        }
                    }
                }
                if !(results.authors ?? []).isEmpty {
                    Section(header: Text(l10n("Authors")).foregroundColor(ShelfStyle.secondaryText)) {
                        ForEach(results.authors ?? []) { author in
                            relatedRow(author.name, identifier: "search-author-" + author.id, destination: RelatedAuthorView(catalog: search.catalog, authorID: author.id, name: author.name))
                        }
                    }
                }
                if !(results.series ?? []).isEmpty {
                    Section(header: Text(l10n("Series")).foregroundColor(ShelfStyle.secondaryText)) {
                        ForEach(results.series ?? []) { series in
                            relatedRow(series.series.name, identifier: "search-series-" + series.id, destination: RelatedSeriesView(catalog: search.catalog, seriesID: series.id, name: series.series.name))
                        }
                    }
                }
                if !(results.narrators ?? []).isEmpty {
                    Section(header: Text(l10n("Narrators")).foregroundColor(ShelfStyle.secondaryText)) { ForEach(results.narrators ?? []) { narrator in related(narrator.name, group: "narrators", value: narrator.name) } }
                }
                if !(results.tags ?? []).isEmpty {
                    Section(header: Text(l10n("Tags")).foregroundColor(ShelfStyle.secondaryText)) { ForEach(results.tags ?? []) { tag in related(tag.name, group: "tags", value: tag.name) } }
                }
                if search.canShowMore(results) { Button(l10n("Show more results")) { Task { await search.search(more: true) } } }
            }
        }.overlay(FacingPage {
            Label(search.catalog.library.name, systemImage: "books.vertical").font(.headline)
            if case .results(let results) = search.state, let item = results.items.first {
                BookArtwork(item: item, catalog: search.catalog)
                Text(item.title).font(.headline)
            }
        }, alignment: .trailing)
        .navigationTitle(l10n("Search")).navigationBarTitleDisplayMode(.inline)
    }
    private var searchClearance: CGFloat { shortSearch ? 64 : 80 }
    private var shortSearch: Bool { heightClass == .compact && search.presented }

    @ViewBuilder private var itemHeading: some View {
        if !search.presented {
            Text(l10n(search.catalog.library.mediaType == "podcast" ? "Podcasts" : "Books"))
                .foregroundColor(ShelfStyle.secondaryText)
        }
    }

    private func submit() { search.submit() }
    private func related(_ name: String, group: String, value: String) -> some View {
        relatedRow(name, identifier: "search-\(group)-\(value)", destination: CatalogShelf(api: search.catalog.api, library: search.catalog.library, filter: group + "." + Data(value.utf8).base64EncodedString()))
    }
    private func relatedRow<Destination: View>(_ name: String, identifier: String, destination: Destination) -> some View {
        NavigationLink(destination: destination) {
            Text(name).foregroundColor(.primary).padding(.vertical, 4)
        }.accessibilityIdentifier(identifier)
    }
}

/// On iOS 14 the navigation controller, rather than an embedded fixed-height bar, owns search.
private struct LegacyNavigationSearch: UIViewControllerRepresentable {
    @Binding var query: String
    let prompt: String
    let submit: () -> Void
    func makeUIViewController(context: Context) -> SearchBridge { SearchBridge() }
    func updateUIViewController(_ controller: SearchBridge, context: Context) {
        controller.queryChanged = { query = $0 }
        controller.submitted = submit
        controller.search.searchBar.placeholder = prompt
        if controller.search.searchBar.text != query { controller.search.searchBar.text = query }
        controller.attach()
    }
    final class SearchBridge: UIViewController, UISearchResultsUpdating, UISearchBarDelegate {
        let search = UISearchController(searchResultsController: nil)
        var queryChanged: ((String) -> Void)?
        var submitted: (() -> Void)?
        override func viewDidLoad() {
            super.viewDidLoad()
            search.obscuresBackgroundDuringPresentation = false
            search.searchResultsUpdater = self
            search.searchBar.delegate = self
            search.searchBar.searchTextField.accessibilityIdentifier = "library-search"
        }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); attach() }
        func attach() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let navigation = self.navigationController else { return }
                navigation.topViewController?.navigationItem.searchController = self.search
                navigation.topViewController?.navigationItem.hidesSearchBarWhenScrolling = false
            }
        }
        func updateSearchResults(for searchController: UISearchController) { queryChanged?(searchController.searchBar.text ?? "") }
        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder(); submitted?() }
    }
}
