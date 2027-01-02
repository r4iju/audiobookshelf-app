import SwiftUI
import UIKit

@MainActor final class LibrarySearchStore: ObservableObject {
    struct Answer: Identifiable {
        let catalog: CatalogStore
        let response: SearchResponse
        var id: String { catalog.id }
    }
    struct Failure: Identifiable {
        let catalog: CatalogStore
        let message: String
        var id: String { catalog.id }
    }
    enum State { case idle, loading, results([Answer], [Failure]), failed(String) }
    @Published private(set) var state: State = .idle
    @Published var presented = false
    @Published var query = "" { didSet { schedule() } }
    /// The libraries to search. A search is repeated when one joins or leaves the account.
    var catalogs: [CatalogStore] = [] {
        didSet {
            guard catalogs.map(ObjectIdentifier.init) != oldValue.map(ObjectIdentifier.init) else { return }
            answered = nil
            if !paused { submit() }
        }
    }
    enum Matches: CaseIterable {
        case titles, episodes, authors, series, narrators, tags
        func count(in response: SearchResponse) -> Int {
            switch self {
            case .titles: return response.items.count
            case .episodes: return response.episodes?.count ?? 0
            case .authors: return response.authors?.count ?? 0
            case .series: return response.series?.count ?? 0
            case .narrators: return response.narrators?.count ?? 0
            case .tags: return response.tags?.count ?? 0
            }
        }
    }
    private var pending: Task<Void, Never>?
    private var generation = UUID()
    private var limit = 0
    private var paused = false
    /// The query `state` answers.
    private var answered: String?
    private var text: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Several libraries share the screen, so each starts with fewer results.
    private var step: Int { catalogs.count > 1 ? 6 : 12 }

    /// Leaves a search unfinished until `resume`.
    func pause() {
        paused = true
        pending?.cancel()
        generation = UUID()
        if case .loading = state { state = .idle }
    }
    func resume() {
        paused = false
        if !text.isEmpty, answered != text { submit() }
    }
    func submit() { pending?.cancel(); pending = Task { if !Task.isCancelled { await search() } } }
    private func schedule() {
        pending?.cancel()
        generation = UUID()
        if text.isEmpty {
            state = .idle; answered = nil
            return
        }
        pending = Task {
            do { try await Task.sleep(nanoseconds: 350_000_000) }
            catch { return }
            await search()
        }
    }

    func search(more: Bool = false) async {
        let text = text, request = UUID()
        generation = request
        answered = nil
        guard !text.isEmpty, !catalogs.isEmpty else { state = .idle; return }
        limit = more ? limit + step : step
        state = .loading
        let limit = limit, catalogs = catalogs
        let found = await withTaskGroup(of: (Int, Result<SearchResponse, Error>).self) { group in
            for (index, catalog) in catalogs.enumerated() {
                group.addTask { @MainActor in
                    do { return (index, .success(try await catalog.api.search(libraryID: catalog.id, query: text, limit: limit))) }
                    catch { return (index, .failure(error)) }
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        guard generation == request else { return }
        var answers: [Answer] = [], failures: [Failure] = []
        for (index, catalog) in catalogs.enumerated() {
            switch found[index] {
            case .success(let response)?: if !response.isEmpty { answers.append(Answer(catalog: catalog, response: response)) }
            case .failure(let error)?: failures.append(Failure(catalog: catalog, message: ConnectionStore.recovery(for: error)))
            case nil: break
            }
        }
        answered = text
        if failures.count == catalogs.count { state = .failed(failures[0].message) }
        else { state = .results(answers, failures) }
    }
    func canShowMore(_ answers: [Answer]) -> Bool {
        answers.contains { answer in Matches.allCases.contains { $0.count(in: answer.response) >= limit } }
    }
}

struct LibrarySearch: View {
    enum Presentation {
        case navigation, tab
        #if ABS_SDK_26
        case inline(close: () -> Void)
        #endif
    }

    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.bookFold) private var fold
    @ObservedObject private var kinds = LibraryKinds.shared
    @ObservedObject var catalogs: LibraryCatalogs
    @ObservedObject var search: LibrarySearchStore
    var presentation: Presentation = .navigation
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        systemSearch.navigationTitle(l10n("Search")).navigationBarTitleDisplayMode(.inline)
            .onReceive(catalogs.$all) { search.catalogs = $0 }
            .onAppear(perform: search.resume)
            .onDisappear(perform: search.pause)
    }
    @ViewBuilder private var systemSearch: some View {
        switch presentation {
        #if ABS_SDK_26
        case .inline(let close):
            if #available(iOS 26, *) {
                // The native search tab hides its own editor with the bar. Keep this field in the page.
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            PhoneSearchField(search: search, prompt: l10n("Search"))
                                .frame(maxWidth: .infinity)
                            Button(role: .close, action: close) {
                                Label(l10n("Cancel"), systemImage: "xmark")
                                    .labelStyle(.iconOnly).font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                            }
                            .controlSize(.large).buttonStyle(.bordered).buttonBorderShape(.circle)
                            .frame(minWidth: 44, minHeight: 44)
                        }
                        .padding(.leading, max(20, 32 - geometry.safeAreaInsets.leading))
                        .padding(.trailing, fold == nil ? max(20, 32 - geometry.safeAreaInsets.trailing) : 20)
                        .padding(.vertical, 8)
                        .frame(width: fold?.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        resultList.contentMargins(.top, 0, for: .scrollContent)
                    }
                    .background(appearance.background)
                    .overlay(preview, alignment: .trailing)
                }
                .toolbarVisibility(.hidden, for: .navigationBar)
                .toolbarVisibility(search.presented ? .hidden : .automatic, for: .tabBar)
            } else { results }
        #endif
        case .tab:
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
        case .navigation:
            if #available(iOS 17.1, *) {
                // An active field would otherwise hide the bar that holds iPad's tabs, with no other way out of Search.
                results.searchable(text: $search.query, isPresented: $search.presented, placement: .navigationBarDrawer(displayMode: .always), prompt: l10n("Books, podcasts, authors, series…"))
                    .searchPresentationToolbarBehavior(.avoidHidingContent)
                    .onSubmit(of: .search, submit)
            } else if #available(iOS 15, *) {
                results.searchable(text: $search.query, placement: .navigationBarDrawer(displayMode: .always), prompt: l10n("Books, podcasts, authors, series…"))
                    .onSubmit(of: .search, submit)
            } else {
                results.background(LegacyNavigationSearch(query: $search.query, prompt: l10n("Books, podcasts, authors, series…"), submit: submit).frame(width: 0, height: 0))
            }
        }
    }
    private var results: some View {
        resultList.overlay(preview, alignment: .trailing)
    }
    private var resultList: some View {
        ShelfList {
            Section {
                switch search.state {
                case .idle where catalogs.all.isEmpty:
                    NoLibraries()
                case .idle:
                    VStack(alignment: .leading, spacing: 8) {
                        Text(invitation).font(.headline)
                        Text(l10n("Books, podcasts, authors, series…")).foregroundColor(ShelfStyle.secondaryText)
                    }.padding(.vertical, 6)
                case .loading:
                    ProgressView(l10n("Searching your library…")).padding(.vertical, 24).frame(maxWidth: .infinity)
                case .failed(let error):
                    RecoveryCard(message: error, retry: submit)
                case .results(let answers, let failures):
                    if answers.isEmpty && failures.isEmpty {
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
            if case .results(let answers, let failures) = search.state {
                ForEach(answers) { answer in
                    let found = LibrarySearchStore.Matches.allCases.filter { $0.count(in: answer.response) > 0 }
                    ForEach(found, id: \.self) { matches in
                        Section(header: heading(matches, in: answer.catalog, first: matches == found.first)) { rows(matches, of: answer) }
                    }
                }
                if !failures.isEmpty {
                    Section {
                        ForEach(failures) { failure in RecoveryCard(title: failure.catalog.library.name, message: failure.message, retry: submit) }
                    }
                }
                if search.canShowMore(answers) { Button(l10n("Show more results")) { Task { await search.search(more: true) } } }
            }
        }
    }

    private var several: Bool { catalogs.all.count > 1 }
    private var invitation: String {
        if several { return l10n("Search all your libraries.") }
        return catalogs.all.first?.reads == true ? l10n("Find your next read.") : l10n("Find your next listen.")
    }

    private var preview: some View {
        FacingPage {
            if case .results(let answers, _) = search.state, let first = answers.first(where: { !$0.response.items.isEmpty }), let item = first.response.items.first {
                Label(first.catalog.library.name, systemImage: kinds.symbol(first.catalog.library)).font(.headline)
                BookArtwork(item: item, catalog: first.catalog)
                Text(item.title).font(.headline)
            } else {
                ForEach(catalogs.all) { catalog in
                    Label(catalog.library.name, systemImage: kinds.symbol(catalog.library)).font(.headline)
                }
            }
        }
    }
    /// A phone's keyboard leaves little room for results while the field is in use.
    private var compact: Bool {
        if case .navigation = presentation { return false }
        return search.presented
    }
    private var searchClearance: CGFloat { shortSearch ? 64 : 80 }
    private var shortSearch: Bool { heightClass == .compact && compact }

    /// Names the library above its first matches, and what the matches are where the rows do not show it.
    @ViewBuilder private func heading(_ matches: LibrarySearchStore.Matches, in catalog: CatalogStore, first: Bool) -> some View {
        let titles = matches == .titles
        VStack(alignment: .leading, spacing: 4) {
            if several && first { Text(catalog.library.name).font(.title3.weight(.semibold)).foregroundColor(.primary) }
            if !titles || !several && !search.presented {
                Text(title(of: matches, in: catalog)).foregroundColor(ShelfStyle.secondaryText)
            }
        }
    }

    private func title(of matches: LibrarySearchStore.Matches, in catalog: CatalogStore) -> String {
        switch matches {
        case .titles: return catalog.library.mediaType == "podcast" ? l10n("Podcasts") : l10n("Books")
        case .episodes: return l10n("Episodes")
        case .authors: return l10n("Authors")
        case .series: return l10n("Series")
        case .narrators: return l10n("Narrators")
        case .tags: return l10n("Tags")
        }
    }

    private func submit() { search.submit() }

    @ViewBuilder private func rows(_ matches: LibrarySearchStore.Matches, of answer: LibrarySearchStore.Answer) -> some View {
        let catalog = answer.catalog, response = answer.response
        switch matches {
        case .titles:
            ForEach(response.items) { item in
                NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: nil)) {
                    if compact {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                            if !item.author.isEmpty { Text(item.author).font(.caption).foregroundColor(ShelfStyle.secondaryText) }
                        }
                    } else {
                        BookCard(item: item, catalog: catalog, listLayout: true)
                    }
                }.accessibilityIdentifier("search-\(item.id)")
            }
        case .episodes:
            ForEach(response.episodes ?? []) { result in
                if let episode = result.libraryItem.recentEpisode {
                    NavigationLink(destination: BookDetails(item: result.libraryItem, catalog: catalog, progress: nil, episode: episode)) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(episode.title).font(.headline).foregroundColor(.primary)
                            Text(result.libraryItem.title).font(.subheadline).foregroundColor(ShelfStyle.secondaryText)
                            if let duration = episode.duration { Text(ShelfTime.describe(duration)).font(.caption).foregroundColor(ShelfStyle.secondaryText) }
                        }.padding(.vertical, 4)
                    }.accessibilityIdentifier("search-episode-\(episode.id)")
                }
            }
        case .authors:
            ForEach(response.authors ?? []) { author in
                NavigationLink(author.name, destination: RelatedAuthorView(catalog: catalog, authorID: author.id, name: author.name)).accessibilityIdentifier("search-author-" + author.id)
            }
        case .series:
            ForEach(response.series ?? []) { series in
                NavigationLink(series.series.name, destination: RelatedSeriesView(catalog: catalog, seriesID: series.id, name: series.series.name)).accessibilityIdentifier("search-series-" + series.id)
            }
        case .narrators: ForEach(response.narrators ?? []) { narrator in filtered(narrator.name, catalog, group: "narrators") }
        case .tags: ForEach(response.tags ?? []) { tag in filtered(tag.name, catalog, group: "tags") }
        }
    }
    private func filtered(_ name: String, _ catalog: CatalogStore, group: String) -> some View {
        NavigationLink(name, destination: CatalogShelf(api: catalog.api, library: catalog.library, filter: group + "." + Data(name.utf8).base64EncodedString()))
            .accessibilityIdentifier("search-\(group)-\(name)")
    }
}

#if ABS_SDK_26
@available(iOS 26, *)
private struct PhoneSearchField: UIViewControllerRepresentable {
    @ObservedObject var search: LibrarySearchStore
    let prompt: String

    func makeUIViewController(context: Context) -> Controller { Controller(search: search) }

    func updateUIViewController(_ controller: Controller, context: Context) {
        let field = controller.field
        if field.placeholder != prompt {
            field.accessibilityLabel = prompt
            field.attributedPlaceholder = NSAttributedString(string: prompt, attributes: [.foregroundColor: UIColor(ShelfStyle.secondaryText)])
        }
        // Echoing the user's edits back into UIKit disrupts marked text and the insertion point.
        if field.text != search.query, field.markedTextRange == nil { field.text = search.query }
        controller.focusIfNeeded()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: Controller, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let line = uiViewController.field.font?.lineHeight ?? 0
        return CGSize(width: width, height: max(44, ceil(line) + 16))
    }

    final class Controller: UIViewController, UISearchTextFieldDelegate {
        let field = UISearchTextField()
        let search: LibrarySearchStore

        init(search: LibrarySearchStore) {
            self.search = search
            super.init(nibName: nil, bundle: nil)
            field.accessibilityIdentifier = "library-search"
            field.accessibilityTraits.insert(.searchField)
            field.delegate = self
            field.font = .preferredFont(forTextStyle: .body)
            field.adjustsFontForContentSizeCategory = true
            field.clearButtonMode = .always
            field.returnKeyType = .search
            field.enablesReturnKeyAutomatically = true
            field.autocorrectionType = .no
            field.autocapitalizationType = .none
            field.addTarget(self, action: #selector(edited), for: .editingChanged)
        }
        required init?(coder: NSCoder) { nil }
        override func loadView() { view = field }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            focusIfNeeded()
        }
        func focusIfNeeded() {
            if search.presented, field.window != nil, !field.isFirstResponder { field.becomeFirstResponder() }
        }
        @objc private func edited() { search.query = field.text ?? "" }
        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !search.presented { search.presented = true }
        }
        func textFieldDidEndEditing(_ textField: UITextField) {
            if search.presented { search.presented = false }
        }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            search.submit()
            textField.resignFirstResponder()
            return false
        }
    }
}
#endif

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
