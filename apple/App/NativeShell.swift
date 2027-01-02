import SwiftUI

/// Navigation owns its selection independently of the playback and account stores.
private enum ShellDestination: String, CaseIterable, Identifiable {
    case home, library, downloads, search, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: return "Home"
        case .library: return "Library"
        case .downloads: return "Downloads"
        case .search: return "Search"
        case .settings: return "Settings"
        }
    }
    var symbol: String {
        switch self {
        case .home: return "house"
        case .library: return "books.vertical"
        case .downloads: return "arrow.down.circle"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}

/// Home and Search cover every library of the account. Library shows one at a time.
struct NativeShell: View {
    @EnvironmentObject private var connection: ConnectionStore
    @EnvironmentObject private var realtime: NativeRealtime
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selected = ShellDestination.home
    @State private var beforeSearch = ShellDestination.home
    @StateObject private var catalogs: LibraryCatalogs
    @StateObject private var search: LibrarySearchStore
    @State private var libraryRoot = LibraryRoot()
    @StateObject private var tabRoom = TabRoom()

    init(catalogs: @autoclosure @escaping () -> LibraryCatalogs) {
        _catalogs = StateObject(wrappedValue: catalogs())
        _search = StateObject(wrappedValue: LibrarySearchStore())
    }

    var body: some View {
        shell
            .onReceive(connection.$libraries) { libraries in
                catalogs.update(libraries)
                Task { await catalogs.open() }
            }
            .onReceive(catalogs.$browsedID.dropFirst()) { connection.browsedLibrary = $0 }
            .onReceive(realtime.events) { catalogs.receive($0) }
            .onChange(of: selected) { _ in tabRoom.set(false) }
            .environment(\.tabRoom, tabRoom)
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
                        Button { selected = item } label: { Label(l10n(item.title), systemImage: item.symbol) }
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
                    // Dismissing the system's field empties it, so on iPad it stays as it was left.
                    if destination == .search || UIDevice.current.userInterfaceIdiom == .phone { search.presented = destination == .search }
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
            Tab(l10n("Home"), systemImage: "house", value: .home) { destination(.home) }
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
                destination(item).tabItem { Label(l10n(item.title), systemImage: item.symbol) }.tag(item)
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
                LibrarySearch(catalogs: catalogs, search: search, presentation: .inline {
                    search.query = ""
                    selected = beforeSearch
                })
            }
        } else if #available(iOS 26, *), UIDevice.current.userInterfaceIdiom == .phone {
            NativeNavigation { LibrarySearch(catalogs: catalogs, search: search, presentation: .tab) }
                .searchable(text: $search.query, isPresented: $search.presented, prompt: Text(l10n("Search")).foregroundColor(ShelfStyle.secondaryText))
                .onSubmit(of: .search, search.submit)
        } else { legacySearchDestination }
        #else
        legacySearchDestination
        #endif
    }

    private var legacySearchDestination: some View {
        NativeNavigation { LibrarySearch(catalogs: catalogs, search: search) }
    }

    private func destination(_ item: ShellDestination) -> some View {
        destinationContent(item).modifier(NativePlaybackInset()).tabsGiveRoom(tabRoom)
    }

    @ViewBuilder private func destinationContent(_ item: ShellDestination) -> some View {
        switch item {
        case .library:
            NativeNavigation { LibraryBrowser(catalogs: catalogs).background(LibraryRootMarker(root: libraryRoot).accessibilityHidden(true)) }
        case .home:
            NativeNavigation {
                HomeView(catalogs: catalogs) { catalog in
                    libraryRoot.show()
                    catalogs.browse(catalog.id)
                    selected = .library
                }
            }
        case .downloads: DownloadsView(openLibrary: { selected = .library })
        case .search:
            searchDestination
        case .settings: NativeNavigation { NativeSettings() }
        }
    }
}
