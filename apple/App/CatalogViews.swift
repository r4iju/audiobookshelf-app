import SwiftUI

struct CatalogShelf: View {
    @Environment(\.bookFold) private var fold
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var connection: ConnectionStore
    @EnvironmentObject private var realtime: NativeRealtime
    @StateObject private var catalog: CatalogStore
    @AppStorage("previewListLayout") private var listLayout = false
    @State private var filterOptions = false
    @State private var addingPodcast = false
    @ObservedObject private var kinds = LibraryKinds.shared
    @Environment(\.nativeStrings) private var l10n
    let listenNow: Bool
    /// The catalog keeps the library it was opened with; this one follows a rename.
    private let library: Library
    init(api: APIClient, library: Library, filter: String? = nil, listenNow: Bool = false) {
        self.listenNow = listenNow; self.library = library
        _catalog = StateObject(wrappedValue: CatalogStore(api: api, library: library, filter: filter))
    }
    var body: some View {
        Group {
            if case .content(let content) = catalog.state, content.items.isEmpty && content.continuing.isEmpty && !content.hasMore {
                emptyShelf
            } else if listLayout, case .content(let content) = catalog.state, !listenNow {
                list(content)
            } else { grid }
        }.accessibilityIdentifier("catalog").background(appearance.background)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(listenNow ? l10n(catalog.reads ? "Read Now" : "Listen Now") : library.name)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !listenNow && heightClass != .compact {
                        LibrarySwitcher(current: catalog.library) { Image(systemName: changeLibrarySymbol).frame(minWidth: 44, minHeight: 44) }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !listenNow { HStack(spacing: 0) {
                        Menu {
                            Button(l10n("Title A–Z")) { sort(.title, descending: false) }
                            Button(l10n("Title Z–A")) { sort(.title, descending: true) }
                            Button(l10n("Newest first")) { sort(.added, descending: true) }
                            Divider()
                            ForEach(CatalogSort.available(for: catalog.library.mediaType, reads: catalog.reads), id: \.self) { choice in Button(l10n(choice.name(reads: catalog.reads))) { sort(choice, descending: catalog.descending) } }
                            Button(l10n(catalog.descending ? "Ascending order" : "Descending order")) { sort(catalog.sort, descending: !catalog.descending) }
                        } label: { Image(systemName: "arrow.up.arrow.down").frame(width: 44, height: 44) }.accessibilityLabel(l10n("Sort library"))
                        Button { filterOptions = true } label: { Image(systemName: catalog.filter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill").frame(width: 44, height: 44) }.accessibilityLabel(l10n("Filter library"))
                    } }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        if !listenNow && heightClass == .compact {
                            LibrarySwitcher(current: catalog.library) { Label(l10n("Change library"), systemImage: changeLibrarySymbol) }
                        }
                        if catalog.library.mediaType == "podcast", case .content(let content) = catalog.state, content.user.canManagePodcasts {
                            Button(l10n("Add podcast")) { addingPodcast = true }
                        }
                        Button(l10n("Refresh")) { Task { await connection.refreshLibraries(); await catalog.reload() } }
                    } label: { Image(systemName: "ellipsis") }.accessibilityLabel(l10n("Library actions"))
                }
            }.onAppear { Task { if case .loading = catalog.state { await catalog.reload() } else { await catalog.refreshProgressIfNeeded() } } }
            .onReceive(realtime.events) { event in catalog.receive(event) }
            .sheet(isPresented: $filterOptions) { CatalogFilterOptions(catalog: catalog, presented: $filterOptions) }
            .sheet(isPresented: $addingPodcast) { AddPodcast(catalog: catalog, presented: $addingPodcast) }
    }

    private var changeLibrarySymbol: String {
        if #available(iOS 15, *) { return "rectangle.2.swap" }
        return "arrow.left.arrow.right"
    }

    private var emptyShelf: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: catalog.filter == nil ? "books.vertical" : "line.3.horizontal.decrease.circle")
                    .font(.largeTitle).foregroundColor(ShelfStyle.accent).accessibilityHidden(true)
                Text(l10n(catalog.filter == nil ? "This library is empty. Add titles on your server, then refresh." : "No titles match this filter. Choose another filter to continue."))
                    .font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Button {
                    Task { await connection.refreshLibraries(); await catalog.changeFilter(nil) }
                } label: {
                    Text(l10n(catalog.filter == nil ? "Refresh" : "All titles")).frame(minHeight: 44)
                }.nativeGlassButton()
                if !listenNow && fold == nil { groups }
            }.frame(maxWidth: 440).frame(maxWidth: .infinity).padding(32)
        }.modifier(PhonePage())
            .overlay(FacingPage { if !listenNow { groups } }, alignment: .trailing)
    }

    private var columns: [GridItem] {
        if listLayout { return [GridItem(.flexible(), alignment: .top)] }
        let range: ClosedRange<CGFloat> = sizeCategory.isAccessibilityCategory ? 300...660 : 140...210
        return [GridItem(.adaptive(minimum: range.lowerBound, maximum: range.upperBound), spacing: 16, alignment: .top)]
    }

    private var libraryComplete: Bool {
        guard !listenNow, case .content(let content) = catalog.state else { return false }
        return !content.hasMore
    }

    private var grid: some View {
        ScrollView {
            switch catalog.state {
            case .loading:
                CatalogStatus(title: l10n("Opening your books…"), message: catalog.library.name, symbol: "books.vertical", loading: true).padding(24)
            case .failed(let error):
                RecoveryCard(message: error) { Task { await catalog.reload() } }.padding(24)
            case .content(let content):
                VStack(alignment: .leading, spacing: 18) {
                    if fold == nil { highlights(content) }
                    if listenNow { home(content) } else { library(content) }
                }.padding(20).frame(maxWidth: 1400).frame(maxWidth: .infinity)
                    .background(CatalogContentMarker())
                    .id(CatalogBoundary.content)
            }
        }.modifier(CatalogPosition(libraryComplete: libraryComplete))
            .modifier(CatalogScrollEdge())
            .modifier(PhonePage())
            .overlay(FacingPage {
                if case .content(let content) = catalog.state { highlights(content) }
            }, alignment: .trailing)
    }

    @ViewBuilder private func library(_ content: CatalogStore.Catalog) -> some View {
        HStack {
            Text(l10n(catalog.library.mediaType == "podcast" ? "All podcasts" : "All books")).font(.title3.weight(.semibold))
            Text("\(content.total)").font(.subheadline).foregroundColor(ShelfStyle.secondaryText)
            Spacer()
            Button { NativeHaptic.impact("layout"); listLayout.toggle() } label: { Image(systemName: listLayout ? "square.grid.2x2" : "list.bullet").frame(minWidth: 44, minHeight: 44) }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel(l10n(listLayout ? "Show covers" : "Show list"))
        }
        cards(content.items, content)
        if let error = content.pageError {
            RecoveryCard(message: error) { Task { await catalog.loadMore() } }
        } else if content.hasMore {
            ProgressView().frame(maxWidth: .infinity).padding(20)
        }
    }

    /// What is new and what was finished. A server that has neither shelf shows the first books of the library.
    @ViewBuilder private func home(_ content: CatalogStore.Catalog) -> some View {
        let fresh = content.recent.filter { $0 != opener(content) }
        shelf("Recently added", fresh, content)
        shelf("Finished", content.finished, content)
        if content.recent.isEmpty && content.finished.isEmpty {
            Text(l10n("From your library")).font(.title3.weight(.semibold))
            cards(Array(content.items.prefix(6)), content)
        }
    }

    private func cards(_ items: [LibraryItem], _ content: CatalogStore.Catalog) -> some View {
        LazyVGrid(columns: columns, spacing: 22) {
            ForEach(items, id: \.shelfID) { item in
                NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content), episode: item.recentEpisode)) {
                    BookCard(item: item, catalog: catalog, listLayout: listLayout || sizeCategory.isAccessibilityCategory, progress: progress(item, content))
                }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier("book-\(item.id)")
                    .background(CatalogMarker(bookID: item.id))
                    .onAppear {
                        if !listenNow && item.id == content.items.last?.id { Task { await catalog.loadMore() } }
                    }
            }
        }.catalogTargets()
    }

    @ViewBuilder private func shelf(_ title: String, _ items: [LibraryItem], _ content: CatalogStore.Catalog) -> some View {
        if !items.isEmpty {
            Text(l10n(title)).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if sizeCategory.isAccessibilityCategory {
                cards(Array(items.prefix(6)), content)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(items.prefix(20), id: \.shelfID) { item in
                            NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content), episode: item.recentEpisode)) {
                                BookCard(item: item, catalog: catalog, listLayout: false, progress: progress(item, content)).frame(width: 132)
                            }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier("book-\(item.id)")
                        }
                    }.padding(.horizontal, 20).padding(.bottom, 6).catalogTargets()
                }.padding(.horizontal, -20).clipped()
            }
        }
    }

    /// The newest book, offered when nothing has been started.
    private func opener(_ content: CatalogStore.Catalog) -> LibraryItem? {
        listenNow && content.continuing.isEmpty && content.reading.isEmpty ? content.recent.first : nil
    }

    @ViewBuilder private func highlights(_ content: CatalogStore.Catalog) -> some View {
        continueShelf("Continue listening", content.continuing, content, reading: false)
        continueShelf("Continue reading", content.reading, content, reading: true)
        if let item = opener(content) {
            Text(l10n(item.media.readsOnly ? "Start reading" : "Start listening")).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content))) {
                OpenerCard(item: item, catalog: catalog, large: fold != nil)
            }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier("opener-\(item.id)")
        }
        if !listenNow {
            if #available(iOS 16, *) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 24) { groups }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 8) { groups }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) { groups }
            }
        }
    }

    @ViewBuilder private func continueShelf(_ title: String, _ items: [LibraryItem], _ content: CatalogStore.Catalog, reading: Bool) -> some View {
        if !items.isEmpty {
            Text(l10n(title)).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if fold != nil || items.count == 1 {
                VStack(alignment: .leading, spacing: 16) { continuing(items, content, reading: reading) }
            } else if sizeCategory.isAccessibilityCategory {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 16) { continuing(items, content, reading: reading) }
            } else if items.count == 2 {
                let pair = GridItem(.adaptive(minimum: ContinueCardWidth.minimum), spacing: 16)
                LazyVGrid(columns: [pair], spacing: 16) { continuing(items, content, reading: reading) }
                    .frame(maxWidth: 832)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 16) {
                        continuing(items, content, reading: reading, carousel: true)
                    }.fixedSize(horizontal: false, vertical: true).catalogTargets()
                }
                .alignContinueCards()
            }
        }
    }

    private func continuing(_ items: [LibraryItem], _ content: CatalogStore.Catalog, reading: Bool, carousel: Bool = false) -> some View {
        ForEach(items, id: \.shelfID) { item in
            NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content), episode: item.recentEpisode)) {
                ContinueCard(item: item, catalog: catalog, progress: progress(item, content), reading: reading)
            }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier((reading ? "reading-" : "continue-") + item.id)
                .modifier(ContinueCardWidth(carousel: carousel))
        }
    }

    @ViewBuilder private var groups: some View {
        if catalog.library.mediaType == "book" {
            NavigationLink(destination: AudioGroupList(catalog: catalog, kind: .collection)) {
                Label(l10n("Collections"), systemImage: "square.stack").frame(minHeight: 44)
            }
        }
        if !catalog.reads {
            NavigationLink(destination: AudioGroupList(catalog: catalog, kind: .playlist)) {
                Label(l10n("Playlists"), systemImage: "music.note.list").frame(minHeight: 44)
            }
        }
    }

    private func list(_ content: CatalogStore.Catalog) -> some View {
        ShelfList {
            if fold == nil {
                continueRows("Continue listening", content.continuing, content, reading: false)
                continueRows("Continue reading", content.reading, content, reading: true)
            }
            if fold == nil { Section { groups } }
            Section(header: HStack {
                Text(l10n(catalog.library.mediaType == "podcast" ? "All podcasts" : "All books"))
                Text("\(content.total)")
                Spacer()
                Button { NativeHaptic.impact("layout"); listLayout.toggle() } label: { Image(systemName: "square.grid.2x2").frame(minWidth: 44, minHeight: 44) }
                    .buttonStyle(PlainButtonStyle()).accessibilityLabel(l10n("Show covers"))
            }.foregroundColor(ShelfStyle.secondaryText)) {
                ForEach(content.items) { item in
                    NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content))) {
                        BookCard(item: item, catalog: catalog, listLayout: true, progress: progress(item, content))
                    }.accessibilityIdentifier("book-\(item.id)")
                        .onAppear { if item.id == content.items.last?.id { Task { await catalog.loadMore() } } }
                }
                if let error = content.pageError { RecoveryCard(message: error) { Task { await catalog.loadMore() } } }
                else if content.hasMore { ProgressView().frame(maxWidth: .infinity).padding(20) }
            }
        }.overlay(FacingPage { highlights(content) }, alignment: .trailing)
    }

    @ViewBuilder private func continueRows(_ title: String, _ items: [LibraryItem], _ content: CatalogStore.Catalog, reading: Bool) -> some View {
        if !items.isEmpty {
            Section(header: Text(l10n(title)).foregroundColor(ShelfStyle.secondaryText)) {
                ForEach(items, id: \.shelfID) { item in
                    NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content), episode: item.recentEpisode)) {
                        HStack(spacing: 14) {
                            BookArtwork(item: item, catalog: catalog).frame(width: catalog.reads ? 46 : 62)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.shelfTitle).font(.body.weight(.semibold)).foregroundColor(.primary)
                                Text(item.shelfSubtitle.isEmpty ? l10n("Unknown author") : item.shelfSubtitle).font(.subheadline).foregroundColor(ShelfStyle.secondaryText)
                                ContinueProgress(progress: progress(item, content), reading: reading)
                            }
                        }.padding(.vertical, 6)
                    }.accessibilityIdentifier((reading ? "reading-" : "continue-") + item.id)
                }
            }
        }
    }

    private func sort(_ choice: CatalogSort, descending: Bool) {
        NativeHaptic.impact("sort")
        Task { await catalog.changeSort(choice, descending: descending) }
    }

    private func progress(_ item: LibraryItem, _ content: CatalogStore.Catalog) -> MediaProgress? {
        content.user.mediaProgress.first { $0.libraryItemId == item.id && $0.episodeId == item.recentEpisode?.id }
    }
}

private extension LibraryItem {
    /// A shelf can hold several episodes of one podcast, each of them an entry of its own.
    var shelfID: String { recentEpisode.map { id + ":" + $0.id } ?? id }
    var shelfTitle: String { recentEpisode?.title ?? title }
    var shelfSubtitle: String { recentEpisode == nil ? author : title }
}

private extension View {
    @ViewBuilder func catalogTargets() -> some View {
        if #available(iOS 17, *) { scrollTargetLayout() } else { self }
    }

    @ViewBuilder func alignContinueCards() -> some View {
        if #available(iOS 17, *) {
            scrollTargetBehavior(.viewAligned).contentMargins(.horizontal, 20, for: .scrollContent).padding(.horizontal, -20).clipped()
        } else { clipped() }
    }
}

private enum CatalogBoundary { case content, viewport }

private struct FirstVisibleBook: PreferenceKey {
    struct Entry: Equatable {
        let id: String
        let origin: CGPoint
    }

    static let defaultValue: Entry? = nil
    static func reduce(value: inout Entry?, nextValue: () -> Entry?) {
        guard let item = nextValue() else { return }
        if let old = value, (old.origin.y, old.origin.x) <= (item.origin.y, item.origin.x) { return }
        value = item
    }
}

private struct CatalogMarker: View {
    let bookID: String

    var body: some View {
        if #available(iOS 18, *) {
            GeometryReader { geometry in
                let frame = geometry.frame(in: .named(CatalogBoundary.viewport))
                Color.clear.preference(key: FirstVisibleBook.self, value: frame.maxY > 0 ? .init(id: bookID, origin: frame.origin) : nil)
            }
        }
    }
}

private struct CatalogPosition: ViewModifier {
    let libraryComplete: Bool
    @State private var firstVisibleBook: String?

    func body(content: Content) -> some View {
        #if ABS_SDK_18
        if #available(iOS 18, *) {
            content.modifier(ResizableCatalogPosition(libraryComplete: libraryComplete))
        } else { legacyPosition(content) }
        #else
        legacyPosition(content)
        #endif
    }

    @ViewBuilder private func legacyPosition(_ content: Content) -> some View {
        if #available(iOS 17, *) { content.scrollPosition(id: $firstVisibleBook, anchor: .top) } else { content }
    }
}

private struct CatalogExtent: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}

private struct CatalogContentMarker: View {
    var body: some View {
        if #available(iOS 18, *) {
            GeometryReader { geometry in
                Color.clear.preference(key: CatalogExtent.self, value: geometry.frame(in: .named(CatalogBoundary.viewport)))
            }
        }
    }
}

#if ABS_SDK_18
@available(iOS 18, *)
private struct ResizableCatalogPosition: ViewModifier {
    let libraryComplete: Bool

    private enum Destination: Equatable {
        case end
        case book(String)
    }

    private struct Layout: Equatable {
        let viewport: CGSize
        let content: CGSize
        let visible: Destination?
        let target: Destination
    }

    @State private var firstVisibleID: String?
    @State private var atTop = true
    @State private var atEnd = false
    @State private var contentSize = CGSize.zero
    @State private var userScrolling = false
    @State private var bookmark: Destination?
    @State private var restoring: Destination?

    private var visible: Destination? {
        guard !atTop else { return nil }
        if atEnd && libraryComplete { return .end }
        return firstVisibleID.map(Destination.book)
    }

    private func scrollPhaseChanged(_ phase: ScrollPhase, geometry: ScrollGeometry) {
        if phase == .tracking { restoring = nil }
        if phase == .interacting || phase == .decelerating {
            userScrolling = true
            restoring = nil
        } else if phase == .idle && userScrolling {
            // Only a user scroll can replace the bookmark. Folding reports several intermediate grids.
            let gap = geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY
            bookmark = libraryComplete && !atTop && gap <= 2 ? .end : visible
            userScrolling = false
        }
    }

    func body(content: Content) -> some View {
        GeometryReader { viewport in
            ScrollViewReader { reader in
                // The usable size and the lazy grid estimates settle independently during a fold.
                let layout = restoring.map {
                    Layout(viewport: viewport.size, content: contentSize, visible: visible, target: $0)
                }
                content
                    .onPreferenceChange(FirstVisibleBook.self) { book in
                        if firstVisibleID != book?.id { firstVisibleID = book?.id }
                    }
                    .onPreferenceChange(CatalogExtent.self) { frame in
                        guard let frame else { return }
                        if contentSize != frame.size { contentSize = frame.size }
                        let top = frame.minY >= -2
                        let end = abs(frame.maxY - viewport.size.height) <= 0.5
                        if atTop != top { atTop = top }
                        if atEnd != end { atEnd = end }
                    }
                    .onScrollPhaseChange { _, phase, context in
                        scrollPhaseChanged(phase, geometry: context.geometry)
                    }
                    .onChange(of: libraryComplete) {
                        if !libraryComplete { bookmark = nil; restoring = nil }
                    }
                    .onDisappear { restoring = nil }
                    .onChange(of: viewport.size) {
                        if !userScrolling { restoring = bookmark }
                    }
                    .task(id: layout) {
                        guard let layout, layout.target != layout.visible else { return }
                        await Task.yield()
                        guard !Task.isCancelled, !userScrolling, restoring == layout.target else { return }
                        switch layout.target {
                        case .end: reader.scrollTo(CatalogBoundary.content, anchor: .bottomLeading)
                        case .book(let id): reader.scrollTo(id, anchor: .topLeading)
                        }
                    }
            }
        }.coordinateSpace(name: CatalogBoundary.viewport)
    }
}
#endif

struct BookArtwork: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.shelfAppearance) private var appearance
    let item: LibraryItem
    let catalog: CatalogStore
    /// Takes the cover's own shape instead of the box covers share in a grid.
    var natural = false
    @State private var image: UIImage?
    @State private var missing = false
    @State private var request: Task<Void, Never>?
    private var pixelDimension: Int { sizeCategory.isAccessibilityCategory ? 1280 : 640 }
    /// Ebook covers are upright, so they stand on a shared baseline rather than float in squares.
    private var upright: Bool { catalog.reads || (natural && item.media.readsOnly) }
    var body: some View {
        // A cover that is already loaded shows at once, so a row scrolled back into view does not flash its placeholder.
        let image = image ?? catalog.loadedArtwork(for: item, maximumPixelDimension: pixelDimension)
        Group {
            if upright { uprightCover(image) } else { squareCover(image) }
        }.accessibilityHidden(true)
            .onAppear { if self.image == nil { loadArtwork() } }
            .onChange(of: pixelDimension) { _ in loadArtwork() }
            .onDisappear { request?.cancel(); request = nil }
    }
    private func squareCover(_ image: UIImage?) -> some View {
        RoundedRectangle(cornerRadius: 12).fill(image == nil ? appearance.card : .clear)
            .aspectRatio(1, contentMode: .fit)
            .overlay(Group {
                if let image { Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12)) }
                else {
                    Image(systemName: item.mediaType == "podcast" ? "mic.fill" : "book.closed.fill").font(.title2)
                        .foregroundColor(ShelfStyle.accent).padding(12)
                }
            })
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
    private func uprightCover(_ image: UIImage?) -> some View {
        let aspect = natural ? image.map { min(max($0.size.width / max($0.size.height, 1), 0.55), 1) } : nil
        return Color.clear.aspectRatio(aspect ?? 2 / 3, contentMode: .fit)
            .overlay(Group {
                if let image { edged(Image(uiImage: image).resizable().scaledToFit()) }
                else if missing { edged(PlainCover(title: item.title, author: item.author)) }
                else { edged(appearance.card) }
            }, alignment: .bottom)
    }
    private func edged<Cover: View>(_ cover: Cover) -> some View {
        cover.clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
    }
    private func loadArtwork() {
        request?.cancel(); image = nil
        let pixels = pixelDimension
        request = Task {
            let loaded = await catalog.artwork(for: item, maximumPixelDimension: pixels)
            guard !Task.isCancelled else { return }
            image = loaded; missing = loaded == nil
        }
    }
}

/// Stands in for a book without a cover, in a cloth color that stays the same for the title.
private struct PlainCover: View {
    let title: String
    let author: String
    private static let cloths = [(0.25, 0.33, 0.42), (0.42, 0.24, 0.22), (0.24, 0.37, 0.31), (0.38, 0.31, 0.45), (0.44, 0.34, 0.20), (0.20, 0.36, 0.42)]
    var body: some View {
        let cloth = Self.cloths[title.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % Self.cloths.count }]
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Color(red: cloth.0, green: cloth.1, blue: cloth.2)
                Color.black.opacity(0.18).frame(width: width * 0.05)
                if width > 80 {
                    VStack(spacing: width * 0.06) {
                        Text(title).font(.system(size: width * 0.115, weight: .semibold, design: .serif)).lineLimit(6).minimumScaleFactor(0.6)
                        Text(author).font(.system(size: width * 0.075, design: .serif)).lineLimit(2).opacity(0.8)
                    }.multilineTextAlignment(.center).foregroundColor(.white)
                        .padding(.leading, width * 0.13).padding(.trailing, width * 0.08)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Image(systemName: "book.closed.fill").foregroundColor(.white.opacity(0.85)).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

struct BookCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.nativeStrings) private var l10n
    let item: LibraryItem
    let catalog: CatalogStore
    let listLayout: Bool
    let progress: MediaProgress?
    /// `LibraryItem` equality compares ids only, so metadata edited elsewhere is held separately for SwiftUI to redraw it.
    private let title: String
    private let author: String
    init(item: LibraryItem, catalog: CatalogStore, listLayout: Bool, progress: MediaProgress? = nil) {
        self.item = item; self.catalog = catalog; self.listLayout = listLayout; self.progress = progress
        title = item.shelfTitle; author = item.shelfSubtitle
    }
    var body: some View {
        Group {
            if listLayout && sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 10) {
                    metadata(title, font: .body.weight(.semibold), color: .primary)
                    HStack(spacing: 12) {
                        BookArtwork(item: item, catalog: catalog).frame(width: 56)
                        VStack(alignment: .leading, spacing: 5) { facts }
                    }
                }.padding(.vertical, 6)
            } else if listLayout {
                HStack(spacing: 16) { BookArtwork(item: item, catalog: catalog).frame(width: catalog.reads ? 46 : 62); labels; Spacer(minLength: 0) }
                    .padding(.vertical, 6)
            } else { VStack(alignment: .leading, spacing: 12) { BookArtwork(item: item, catalog: catalog); labels } }
        }
    }
    private var labels: some View {
        VStack(alignment: .leading, spacing: 5) {
            metadata(title, font: listLayout ? .body.weight(.semibold) : .subheadline.weight(.semibold), color: .primary)
                .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
            facts
        }
    }

    @ViewBuilder private var facts: some View {
        Text(author.isEmpty ? l10n("Unknown author") : author).font(listLayout ? .subheadline : .caption).foregroundColor(ShelfStyle.secondaryText)
            .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 1).frame(maxWidth: .infinity, alignment: .leading)
        status.font(.caption).foregroundColor(ShelfStyle.secondaryText)
    }
    @ViewBuilder private var status: some View {
        if item.media.readsOnly {
            if progress?.isFinished == true {
                Label(l10n("Finished"), systemImage: "checkmark.circle.fill")
            } else if let progress, progress.readingFraction > 0 {
                Text(l10n("{0}% read", MediaProgress.readPercent(progress.readingFraction)))
            } else {
                Text((item.media.readingFormat ?? "").uppercased())
            }
        } else if let duration = item.media.duration, duration > 0 {
            Text(ShelfTime.describe(duration).replacingOccurrences(of: " ", with: "\u{00A0}"))
        }
    }
    private func metadata(_ value: String, font: Font, color: Color) -> some View {
        Text(value).foregroundColor(color).fixedSize(horizontal: false, vertical: true).font(font).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The book the home screen opens with when nothing has been started.
private struct OpenerCard: View {
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.sizeCategory) private var sizeCategory
    let item: LibraryItem
    let catalog: CatalogStore
    let large: Bool
    var body: some View {
        Group {
            if large {
                VStack(alignment: .leading, spacing: 16) {
                    BookArtwork(item: item, catalog: catalog, natural: true).frame(maxWidth: 220, maxHeight: 300, alignment: .leading)
                    labels
                }
            } else {
                HStack(spacing: 18) {
                    if !sizeCategory.isAccessibilityCategory { BookArtwork(item: item, catalog: catalog, natural: true).frame(width: 92) }
                    labels
                }.padding(16).background(appearance.card).cornerRadius(18)
            }
        }.frame(maxWidth: 560, alignment: .leading)
    }
    private var labels: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.headline).foregroundColor(.primary).lineLimit(sizeCategory.isAccessibilityCategory ? nil : 3)
            Text(item.author.isEmpty ? l10n("Unknown author") : item.author).font(.subheadline).foregroundColor(ShelfStyle.secondaryText).lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
        }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ContinueProgress: View {
    @Environment(\.nativeStrings) private var l10n
    let progress: MediaProgress?
    let reading: Bool
    var body: some View {
        let fraction = (reading ? progress?.readingFraction : progress?.fraction) ?? 0
        ProgressView(value: fraction).accentColor(ShelfStyle.accent).accessibilityHidden(true)
        Text(reading && fraction <= 0 ? l10n("Just started") : l10n(reading ? "{0}% read" : "{0}% listened", reading ? MediaProgress.readPercent(fraction) : Int(fraction * 100)))
            .font(.caption).foregroundColor(ShelfStyle.secondaryText)
    }
}

private struct ContinueCardWidth: ViewModifier {
    static let minimum: CGFloat = 268
    let carousel: Bool

    func body(content: Content) -> some View {
        if !carousel { content }
        else if #available(iOS 17, *) {
            content.containerRelativeFrame(.horizontal) { width, _ in
                // Leave the next cover visible inside the scroller, clear of the toolbar.
                let available = max(0, width - 48)
                let count = max(1, floor(available / (Self.minimum + 16)))
                return max(0, available / count - 16)
            }
        } else { content.frame(width: 285) }
    }
}

struct ContinueCard: View {
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.sizeCategory) private var sizeCategory
    let item: LibraryItem
    let catalog: CatalogStore
    let progress: MediaProgress?
    let reading: Bool
    /// Held separately for the same reason as in `BookCard`.
    private let title: String
    private let author: String
    init(item: LibraryItem, catalog: CatalogStore, progress: MediaProgress?, reading: Bool = false) {
        self.item = item; self.catalog = catalog; self.progress = progress; self.reading = reading
        title = item.shelfTitle; author = item.shelfSubtitle
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if sizeCategory.isAccessibilityCategory { heading }
            HStack(spacing: 14) {
                BookArtwork(item: item, catalog: catalog).frame(width: catalog.reads ? 56 : 64)
                VStack(alignment: .leading, spacing: 6) {
                    if !sizeCategory.isAccessibilityCategory { heading }
                    Text(author.isEmpty ? l10n("Unknown author") : author).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                        .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 1).fixedSize(horizontal: false, vertical: true)
                    ContinueProgress(progress: progress, reading: reading)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(16).frame(maxHeight: .infinity).background(appearance.card).cornerRadius(18)
    }

    private var heading: some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundColor(.primary)
            .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2).fixedSize(horizontal: false, vertical: true)
    }
}

struct RecoveryCard: View {
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.nativeStrings) private var l10n
    var title: String? = nil
    var symbol = "wifi.exclamationmark"
    let message: String
    let retry: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(title ?? l10n("Couldn't open this part of your library"), systemImage: symbol).font(.headline)
            Text(message).font(.callout).foregroundColor(ShelfStyle.secondaryText)
            Button(l10n("Try again"), action: retry)
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading).background(appearance.card).cornerRadius(20)
    }
}

enum ShelfTime {
    static func describe(_ seconds: Double, language: NativeLanguage = NativeStrings.current.language) -> String {
        // Unrepresentable metadata is unavailable, rather than a saturated invented duration.
        // The authoritative duration is retained by the media/player stores.
        guard seconds.isFinite, seconds < Double(Int.max / 2) else {
            let strings = NativeStrings(language: language)
            return strings("Duration unavailable")
        }
        let safe = Int(max(seconds, 0))
        if language != .english { return localized(safe, locale: language.locale) }
        if safe < 60 { return "\(safe) sec" }
        if safe < 3600 { return "\(safe / 60) min" }
        return "\(safe / 3600) hr \((safe % 3600) / 60) min"
    }
    /// Other languages use the system's abbreviated units, which follow the same seconds, minutes, then hours and minutes steps.
    private static func localized(_ safe: Int, locale: Locale) -> String {
        let formatter = DateComponentsFormatter()
        var calendar = Calendar.current
        calendar.locale = locale
        formatter.calendar = calendar
        formatter.unitsStyle = .short
        formatter.allowedUnits = safe < 60 ? [.second] : safe < 3600 ? [.minute] : [.hour, .minute]
        formatter.zeroFormattingBehavior = safe < 3600 ? .default : .dropLeading
        return formatter.string(from: TimeInterval(safe - (safe >= 60 ? safe % 60 : 0))) ?? "\(safe)"
    }
}

struct CatalogStatus: View {
    @Environment(\.verticalSizeClass) private var heightClass
    let title: String
    let message: String
    let symbol: String
    var loading = false
    var body: some View {
        VStack(spacing: heightClass == .compact ? 8 : 14) {
            if loading { ProgressView() }
            else if heightClass != .compact { Image(systemName: symbol).font(.largeTitle).foregroundColor(ShelfStyle.secondaryText).accessibilityHidden(true) }
            Text(title).font(.headline).multilineTextAlignment(.center)
            Text(message).font(.subheadline).foregroundColor(ShelfStyle.secondaryText).multilineTextAlignment(.center)
        }.padding(.vertical, heightClass == .compact ? 10 : 28).frame(maxWidth: 520).frame(maxWidth: .infinity)
    }
}

/// Preserve the native bar contrast as covers and rows scroll underneath.
private struct CatalogScrollEdge: ViewModifier {
    @Environment(\.shelfAppearance) private var appearance

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            GeometryReader { geometry in
                let insets = geometry.safeAreaInsets
                content.overlay(alignment: .bottom) {
                    CatalogBottomFade(insets: insets, background: appearance.background)
                }
            }
        } else { content }
    }
}

struct CatalogBottomFade: View {
    let insets: EdgeInsets
    let background: Color

    var body: some View {
        if insets.bottom > 0 {
            // The overlay ends at the safe edge. Only a bottom tab bar needs a lead-in above it.
            let height = insets.bottom + (insets.bottom > 44 ? 12 : 0)
            LinearGradient(stops: [
                .init(color: background.opacity(0), location: 0),
                .init(color: background, location: min(0.5, 24 / height))
            ], startPoint: .top, endPoint: .bottom)
            .frame(height: height)
            .padding(.leading, -insets.leading)
            .padding(.trailing, -insets.trailing)
            .offset(y: insets.bottom)
            .allowsHitTesting(false)
        }
    }
}

/// The libraries of the account, with the open one checked. One library needs no switcher.
struct LibrarySwitcher<Icon: View>: View {
    @EnvironmentObject private var connection: ConnectionStore
    @ObservedObject private var kinds = LibraryKinds.shared
    @Environment(\.nativeStrings) private var l10n
    let current: Library
    @ViewBuilder let label: () -> Icon

    var body: some View {
        if connection.libraries.count > 1 {
            Menu {
                ForEach(connection.libraries) { library in
                    Toggle(isOn: Binding(get: { library.id == current.id }, set: { _ in choose(library) })) {
                        Label(library.name, systemImage: kinds.symbol(library))
                    }.accessibilityIdentifier("library-" + library.id)
                }
            } label: { label() }
                .accessibilityLabel(l10n("Change library"))
        }
    }

    private func choose(_ library: Library) {
        guard library.id != current.id else { return }
        NativeHaptic.impact("library")
        connection.select(library)
    }
}
