import SwiftUI

struct HomeView: View {
    @Environment(\.bookFold) private var fold
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.nativeStrings) private var l10n
    @EnvironmentObject private var connection: ConnectionStore
    @ObservedObject private var catalogs: LibraryCatalogs
    @StateObject private var shelves: HomeShelves
    @State private var returning = false
    private let openLibrary: (CatalogStore) -> Void

    init(catalogs: LibraryCatalogs, openLibrary: @escaping (CatalogStore) -> Void) {
        self.catalogs = catalogs; self.openLibrary = openLibrary
        _shelves = StateObject(wrappedValue: HomeShelves(catalogs))
    }

    var body: some View {
        ScrollView {
            if catalogs.all.isEmpty {
                NoLibraries().padding(24)
            } else if !shelves.ready {
                CatalogStatus(title: l10n("Opening your books…"), symbol: "books.vertical", loading: true).padding(24)
            } else {
                LazyVStack(alignment: .leading, spacing: 30) {
                    if fold == nil { highlights }
                    if shelves.isEmpty {
                        CatalogStatus(title: l10n("This library is empty. Add titles on your server, then refresh."), symbol: "books.vertical")
                    }
                    ForEach(catalogs.all) { catalog in newest(in: catalog) }
                    let finished = shelves.finished
                    if !finished.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            ShelfHeading(title: l10n("Finished"))
                            TitleShelf(entries: finished)
                        }
                    }
                }.padding([.horizontal, .bottom], 20).padding(.top, 8).frame(maxWidth: 1400).frame(maxWidth: .infinity)
            }
        }.givesTabsRoom().modifier(CatalogScrollEdge()).modifier(PhonePage())
            .overlay(FacingPage { if shelves.ready { highlights } }, alignment: .trailing)
            .modifier(PullToRefresh {
                await connection.refreshLibraries()
                await catalogs.refreshShelves(of: catalogs.all)
            })
            .accessibilityIdentifier("home").background(appearance.background)
            .navigationTitle(l10n("Home")).navigationBarTitleDisplayMode(.inline)
            .onAppear {
                // The server does not announce this device's own listening to it.
                if returning { catalogs.refreshSoon(catalogs.all.filter(\.shelvesAsked)) }
                returning = true
            }
    }

    @ViewBuilder private var highlights: some View {
        ContinueShelf(entries: shelves.continuing)
        if let opener = shelves.opener {
            VStack(alignment: .leading, spacing: 14) {
                ShelfHeading(title: l10n(opener.item.media.readsOnly ? "Start reading" : "Start listening"))
                NavigationLink(destination: BookDetails(entry: opener)) {
                    OpenerCard(item: opener.item, catalog: opener.catalog, large: fold != nil)
                }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier("opener-\(opener.item.id)")
            }
        }
    }

    @ViewBuilder private func newest(in catalog: CatalogStore) -> some View {
        let shelf = shelves.newest(in: catalog)
        if let error = catalog.shelvesError {
            RecoveryCard(title: catalog.library.name, message: error) { Task { await catalogs.refreshShelves(of: [catalog]) } }
        } else if !catalog.answered {
            CatalogStatus(title: l10n("Opening your books…"), message: catalog.library.name, symbol: "books.vertical", loading: true)
        } else if !shelf.entries.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Button { openLibrary(catalog) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(catalog.library.name).font(.title3.weight(.semibold)).foregroundColor(.primary)
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundColor(ShelfStyle.secondaryText).accessibilityHidden(true)
                        }
                        Text(l10n(shelf.title)).font(.subheadline).foregroundColor(ShelfStyle.secondaryText)
                    }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(PlainButtonStyle()).accessibilityAddTraits(.isHeader).accessibilityIdentifier("home-library-" + catalog.id)
                TitleShelf(entries: shelf.entries)
            }
        }
    }
}

struct NoLibraries: View {
    @EnvironmentObject private var connection: ConnectionStore
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        VStack(spacing: 4) {
            CatalogStatus(title: l10n("No libraries are available to this account. Ask your server administrator for access."), symbol: "books.vertical")
            Button { Task { await connection.refreshLibraries() } } label: { Text(l10n("Refresh")).frame(minHeight: 44) }.nativeGlassButton()
        }.frame(maxWidth: .infinity)
    }
}

private struct PullToRefresh: ViewModifier {
    let refresh: @MainActor () async -> Void
    func body(content: Content) -> some View {
        if #available(iOS 15, *) {
            // Leaving the screen cancels the gesture's task, which must not look like a library that failed.
            content.refreshable { await Task { await refresh() }.value }
        } else { content }
    }
}
