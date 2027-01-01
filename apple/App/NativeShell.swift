import SwiftUI

/// Navigation owns its selection independently of the playback and account stores.
private enum ShellDestination: String, CaseIterable, Identifiable {
    case listenNow, library, downloads, search, settings
    var id: String { rawValue }
    func title(reads: Bool) -> String {
        switch self {
        case .listenNow: return reads ? "Read Now" : "Listen Now"
        case .library: return "Library"
        case .downloads: return "Downloads"
        case .search: return "Search"
        case .settings: return "Settings"
        }
    }
    func symbol(reads: Bool) -> String {
        switch self {
        case .listenNow: return reads ? "book" : "headphones"
        case .library: return "books.vertical"
        case .downloads: return "arrow.down.circle"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}

struct NativeShell: View {
    @EnvironmentObject private var connection: ConnectionStore
    let library: Library
    var body: some View { NativeShellNavigation(api: connection.api, library: library) }
}

private struct NativeShellNavigation: View {
    @EnvironmentObject private var connection: ConnectionStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var kinds = LibraryKinds.shared
    @State private var selected = ShellDestination.library
    @State private var beforeSearch = ShellDestination.library
    let api: APIClient
    let library: Library
    @StateObject private var search: LibrarySearchStore

    init(api: APIClient, library: Library) {
        self.api = api
        self.library = library
        _search = StateObject(wrappedValue: LibrarySearchStore(catalog: CatalogStore(api: api, library: library)))
    }

    private var reads: Bool { kinds.reads(library) }

    var body: some View {
        shell.onReceive(connection.$screen) { screen in
            if case .shelf(let selectedLibrary) = screen {
                search.select(catalog: CatalogStore(api: api, library: selectedLibrary))
            }
        }
    }

    @ViewBuilder private var shell: some View {
        #if ABS_SDK_18
        if #available(iOS 18, *) {
            PlaybackContainer(content: adaptiveModernTabs, nativeTabAccessory: true)
        } else { legacyShell }
        #else
        legacyShell
        #endif
    }

    @ViewBuilder private var legacyShell: some View {
        if #available(iOS 16, *), UIDevice.current.userInterfaceIdiom == .pad {
            PlaybackContainer(content: NavigationSplitView {
                List {
                    ForEach(ShellDestination.allCases) { item in
                        Button { selected = item } label: { Label(l10n(item.title(reads: reads)), systemImage: item.symbol(reads: reads)) }
                    }
                }.listStyle(SidebarListStyle()).navigationTitle("Bookshelf")
            } detail: {
                // Keep the same native tab container when the sidebar collapses, so each stack survives selection changes.
                legacyTabs.toolbar(sizeClass == .regular ? .hidden : .visible, for: .tabBar)
            })
        } else {
            PlaybackContainer(content: legacyTabs)
        }
    }

    #if ABS_SDK_18
    @available(iOS 18, *) @ViewBuilder private var adaptiveModernTabs: some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            searchableModernTabs.tabViewStyle(.tabBarOnly)
                // The light selection material darkens the background beneath the small tab label.
                .tint(colorScheme == .light ? Color(red: 0.59, green: 0.20, blue: 0.07) : ShelfStyle.accent)
        } else {
            searchableModernTabs.tabViewStyle(.sidebarAdaptable)
        }
    }

    @available(iOS 18, *) @ViewBuilder private var searchableModernTabs: some View {
        #if ABS_SDK_26
        if #available(iOS 26, *) {
            modernTabs.tabViewSearchActivation(usesInlineSearch ? .automatic : .searchTabSelection)
                .onChange(of: selected) { previous, destination in
                    if destination == .search { beforeSearch = previous }
                    search.presented = destination == .search
                }
        } else {
            modernTabs
        }
        #else
        modernTabs
        #endif
    }

    @available(iOS 18, *) private var modernTabs: some View {
        TabView(selection: $selected) {
            Tab(l10n(reads ? "Read Now" : "Listen Now"), systemImage: reads ? "book" : "headphones", value: .listenNow) { destination(.listenNow) }
            Tab(l10n("Library"), systemImage: "books.vertical", value: .library) { destination(.library) }
            Tab(l10n("Downloads"), systemImage: "arrow.down.circle", value: .downloads) { destination(.downloads) }
            Tab(l10n("Settings"), systemImage: "gearshape", value: .settings) { destination(.settings) }
            Tab(value: .search, role: .search) { destination(.search) }
        }
    }

    #endif

    private var legacyTabs: some View {
        TabView(selection: $selected) {
            ForEach(ShellDestination.allCases) { item in
                destination(item).tabItem { Label(l10n(item.title(reads: reads)), systemImage: item.symbol(reads: reads)) }.tag(item)
            }
        }
    }

    private var usesInlineSearch: Bool {
        if #available(iOS 27.1, *) { return UIDevice.current.userInterfaceIdiom == .phone }
        return false
    }

    @ViewBuilder private var searchDestination: some View {
        #if ABS_SDK_26
        if usesInlineSearch {
            NativeNavigation {
                LibrarySearch(search: search, presentation: .inline {
                    search.query = ""
                    selected = beforeSearch
                }).id(library.id)
            }
        } else if #available(iOS 26, *) {
            NativeNavigation { LibrarySearch(search: search, presentation: .tab).id(library.id) }
                .searchable(text: $search.query, isPresented: $search.presented, prompt: Text(l10n("Search")).foregroundColor(ShelfStyle.secondaryText))
                .onSubmit(of: .search, search.submit)
        } else { legacySearchDestination }
        #else
        legacySearchDestination
        #endif
    }

    private var legacySearchDestination: some View {
        NativeNavigation { LibrarySearch(search: search).id(library.id) }
    }

    private func destination(_ item: ShellDestination) -> some View {
        destinationContent(item).modifier(NativePlaybackInset())
    }

    @ViewBuilder private func destinationContent(_ item: ShellDestination) -> some View {
        switch item {
        case .library:
            NativeNavigation { CatalogShelf(api: api, library: library) }.id(library.id)
        case .listenNow:
            NativeNavigation { CatalogShelf(api: api, library: library, listenNow: true) }.id(library.id)
        case .downloads: DownloadsView(openLibrary: { selected = .library })
        case .search:
            searchDestination
        case .settings: NativeNavigation { NativeSettings() }
        }
    }
}
