import SwiftUI

/// The titles of one author, genre or the like, opened from a book or from Search.
struct CatalogShelf: View {
    @EnvironmentObject private var realtime: NativeRealtime
    @StateObject private var catalog: CatalogStore
    init(api: APIClient, library: Library, filter: String) {
        _catalog = StateObject(wrappedValue: CatalogStore(api: api, library: library, filter: filter))
    }
    var body: some View {
        CatalogPage(catalog: catalog)
            .navigationTitle(catalog.library.name).navigationBarTitleDisplayMode(.inline)
            .modifier(CatalogTools(catalog: catalog))
            .onReceive(realtime.events) { event in catalog.receive(event) }
    }
}

/// Sorting, filtering and the other actions for the catalog on screen.
struct CatalogTools: ViewModifier {
    @Environment(\.nativeStrings) private var l10n
    @EnvironmentObject private var connection: ConnectionStore
    @ObservedObject private var kinds = LibraryKinds.shared
    @ObservedObject var catalog: CatalogStore
    @State private var filterOptions = false
    @State private var addingPodcast = false

    func body(content: Content) -> some View {
        content.toolbar {
            // Separate items with names, because a narrow iPad bar moves them into a menu.
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Menu {
                    Button(l10n("Title A–Z")) { sort(.title, descending: false) }
                    Button(l10n("Title Z–A")) { sort(.title, descending: true) }
                    Button(l10n("Newest first")) { sort(.added, descending: true) }
                    Divider()
                    ForEach(CatalogSort.available(for: catalog.library.mediaType, reads: catalog.reads), id: \.self) { choice in Button(l10n(choice.name(reads: catalog.reads))) { sort(choice, descending: catalog.descending) } }
                    Button(l10n(catalog.descending ? "Ascending order" : "Descending order")) { sort(catalog.sort, descending: !catalog.descending) }
                } label: { Label(l10n("Sort library"), systemImage: "arrow.up.arrow.down") }
                Button { filterOptions = true } label: {
                    Label(l10n("Filter library"), systemImage: catalog.filter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                Menu {
                    if catalog.library.mediaType == "podcast", catalog.user?.canManagePodcasts == true {
                        Button(l10n("Add podcast")) { addingPodcast = true }
                    }
                    Button(l10n("Refresh")) { Task { await connection.refreshLibraries(); await catalog.reload() } }
                } label: { Label(l10n("Library actions"), systemImage: "ellipsis") }
            }
        }
        .sheet(isPresented: $filterOptions) { CatalogFilterOptions(catalog: catalog, presented: $filterOptions) }
        .sheet(isPresented: $addingPodcast) { AddPodcast(catalog: catalog, presented: $addingPodcast) }
    }

    private func sort(_ choice: CatalogSort, descending: Bool) {
        NativeHaptic.impact("sort")
        Task { await catalog.changeSort(choice, descending: descending) }
    }
}

/// Every title of one catalog, as covers or as a list.
struct CatalogPage: View {
    @Environment(\.bookFold) private var fold
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var connection: ConnectionStore
    @AppStorage("previewListLayout") private var listLayout = false
    @ObservedObject private var kinds = LibraryKinds.shared
    @Environment(\.nativeStrings) private var l10n
    @ObservedObject var catalog: CatalogStore
    /// False for a library kept open behind the one on screen.
    var shown = true

    var body: some View {
        Group {
            if case .content(let content) = catalog.state, content.items.isEmpty && !content.hasMore {
                emptyShelf
            } else if listLayout, case .content(let content) = catalog.state {
                list(content)
            } else { grid }
        }.accessibilityIdentifier("catalog").background(appearance.background)
            .opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
            .onAppear { Task { await catalog.open(); await catalog.refreshProgressIfNeeded() } }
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
                if fold == nil { groups }
            }.frame(maxWidth: 440).frame(maxWidth: .infinity).padding(32)
        }.modifier(PhonePage())
            .overlay(FacingPage { groups }, alignment: .trailing)
    }

    private var libraryComplete: Bool {
        guard case .content(let content) = catalog.state else { return false }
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
                    if fold == nil { groupLinks }
                    HStack {
                        Text(l10n(catalog.library.mediaType == "podcast" ? "All podcasts" : "All books")).font(.title3.weight(.semibold))
                        Text("\(content.total)").font(.subheadline).foregroundColor(ShelfStyle.secondaryText)
                        Spacer()
                        Button { NativeHaptic.impact("layout"); listLayout = true } label: { Image(systemName: "list.bullet").frame(minWidth: 44, minHeight: 44) }
                            .buttonStyle(PlainButtonStyle()).accessibilityLabel(l10n("Show list"))
                    }
                    cards(content)
                    if let error = content.pageError {
                        RecoveryCard(message: error) { Task { await catalog.loadMore() } }
                    } else if content.hasMore {
                        ProgressView().frame(maxWidth: .infinity).padding(20)
                    }
                }.padding([.horizontal, .bottom], 20).padding(.top, 8).frame(maxWidth: 1400).frame(maxWidth: .infinity)
                    .background(CatalogContentMarker())
                    .id(CatalogBoundary.content)
            }
        }.modifier(CatalogPosition(libraryComplete: libraryComplete))
            .modifier(CatalogScrollEdge())
            .modifier(PhonePage())
            .overlay(facingPage, alignment: .trailing)
    }

    private func cards(_ content: CatalogStore.Catalog) -> some View {
        LazyVGrid(columns: CoverGrid.columns(sizeCategory), spacing: 22) {
            ForEach(content.items) { item in
                NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: catalog.progress(of: item))) {
                    BookCard(item: item, catalog: catalog, listLayout: sizeCategory.isAccessibilityCategory, progress: catalog.progress(of: item))
                }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier("book-\(item.id)")
                    .background(CatalogMarker(bookID: item.id))
                    .onAppear { if item.id == content.items.last?.id { Task { await catalog.loadMore() } } }
            }
        }.catalogTargets()
    }

    private func list(_ content: CatalogStore.Catalog) -> some View {
        ShelfList {
            // Neither the rows nor the heading follow the hidden state of their page.
            if fold == nil { Section { groups.accessibilityHidden(!shown) } }
            Section(header: HStack {
                Text(l10n(catalog.library.mediaType == "podcast" ? "All podcasts" : "All books"))
                Text("\(content.total)")
                Spacer()
                Button { NativeHaptic.impact("layout"); listLayout = false } label: { Image(systemName: "square.grid.2x2").frame(minWidth: 44, minHeight: 44) }
                    .buttonStyle(PlainButtonStyle()).accessibilityLabel(l10n("Show covers"))
            }.foregroundColor(ShelfStyle.secondaryText).accessibilityHidden(!shown)) {
                ForEach(content.items) { item in
                    NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: catalog.progress(of: item))) {
                        BookCard(item: item, catalog: catalog, listLayout: true, progress: catalog.progress(of: item))
                    }.accessibilityIdentifier("book-\(item.id)").accessibilityHidden(!shown)
                        .onAppear { if item.id == content.items.last?.id { Task { await catalog.loadMore() } } }
                }
                if let error = content.pageError { RecoveryCard(message: error) { Task { await catalog.loadMore() } }.accessibilityHidden(!shown) }
                else if content.hasMore { ProgressView().frame(maxWidth: .infinity).padding(20).accessibilityHidden(!shown) }
            }
        }.overlay(facingPage, alignment: .trailing)
    }

    /// The half of a folded-open phone beside the titles.
    private var facingPage: some View {
        FacingPage {
            ContinueShelf(entries: catalog.continuing.latestFirst)
            groupLinks
        }
    }

    @ViewBuilder private var groupLinks: some View {
        if #available(iOS 16, *) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { groups }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { groups }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) { groups }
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
}

private enum CoverGrid {
    static func columns(_ sizeCategory: ContentSizeCategory) -> [GridItem] {
        let range: ClosedRange<CGFloat> = sizeCategory.isAccessibilityCategory ? 300...660 : 140...210
        return [GridItem(.adaptive(minimum: range.lowerBound, maximum: range.upperBound), spacing: 16, alignment: .top)]
    }
}

struct ShelfHeading: View {
    let title: String
    var body: some View { Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader) }
}

/// A row of covers to swipe through, or full-width entries at accessibility text sizes.
struct TitleShelf: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let entries: [ShelfEntry]
    var body: some View {
        if sizeCategory.isAccessibilityCategory {
            LazyVGrid(columns: CoverGrid.columns(sizeCategory), spacing: 22) {
                ForEach(entries.prefix(6)) { entry in
                    link(entry) { BookCard(item: entry.item, catalog: entry.catalog, listLayout: true, progress: entry.progress) }
                }
            }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                // Upright and square covers stand on one line when libraries share the shelf. A lazy row would take its
                // height from the first title and squeeze the covers above longer ones.
                HStack(alignment: .coverBase, spacing: 16) {
                    ForEach(entries.prefix(12)) { entry in
                        link(entry) { BookCard(item: entry.item, catalog: entry.catalog, listLayout: false, progress: entry.progress) }.frame(width: 132)
                    }
                }.padding(.horizontal, 20).padding(.bottom, 6).catalogTargets()
            }.padding(.horizontal, -20)
        }
    }
    private func link<Label: View>(_ entry: ShelfEntry, @ViewBuilder label: () -> Label) -> some View {
        NavigationLink(destination: BookDetails(entry: entry), label: label).buttonStyle(PlainButtonStyle()).accessibilityIdentifier("book-\(entry.item.id)")
    }
}

/// What is being read and listened to.
struct ContinueShelf: View {
    @Environment(\.bookFold) private var fold
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.nativeStrings) private var l10n
    let entries: [ShelfEntry]

    var body: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                ShelfHeading(title: l10n("Continue"))
                if fold != nil || entries.count == 1 {
                    VStack(alignment: .leading, spacing: 16) { cards() }
                } else if sizeCategory.isAccessibilityCategory {
                    LazyVGrid(columns: CoverGrid.columns(sizeCategory), alignment: .leading, spacing: 16) { cards() }
                } else if entries.count == 2 {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: ContinueCardWidth.minimum), spacing: 16)], spacing: 16) { cards() }
                        .frame(maxWidth: 832)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 16) { cards(carousel: true) }
                            .fixedSize(horizontal: false, vertical: true).catalogTargets()
                    }.alignContinueCards()
                }
            }
        }
    }

    private func cards(carousel: Bool = false) -> some View {
        ForEach(entries) { entry in
            NavigationLink(destination: BookDetails(entry: entry)) { ContinueCard(entry: entry) }
                .buttonStyle(PlainButtonStyle()).accessibilityIdentifier("continue-" + entry.item.id)
                .modifier(ContinueCardWidth(carousel: carousel))
        }
    }
}

private extension VerticalAlignment {
    private enum CoverBase: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
    }
    static let coverBase = VerticalAlignment(CoverBase.self)
}

private extension View {
    @ViewBuilder func catalogTargets() -> some View {
        if #available(iOS 17, *) { scrollTargetLayout() } else { self }
    }

    @ViewBuilder func alignContinueCards() -> some View {
        if #available(iOS 17, *) {
            scrollTargetBehavior(.viewAligned).contentMargins(.horizontal, 20, for: .scrollContent).padding(.horizontal, -20)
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
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    BookArtwork(item: item, catalog: catalog).alignmentGuide(.coverBase) { $0[.bottom] }
                    labels
                }
            }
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
struct OpenerCard: View {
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
    let entry: ShelfEntry
    var body: some View {
        ProgressView(value: (entry.listening ? entry.progress?.fraction : entry.progress?.readingFraction) ?? 0).accentColor(ShelfStyle.accent).accessibilityHidden(true)
        Text([entry.reading ? read : nil, entry.listening ? listened : nil].compactMap { $0 }.joined(separator: " · "))
            .font(.caption).foregroundColor(ShelfStyle.secondaryText).fixedSize(horizontal: false, vertical: true)
    }
    private var read: String {
        let fraction = entry.progress?.readingFraction ?? 0
        return fraction > 0 ? l10n("{0}% read", MediaProgress.readPercent(fraction)) : l10n("Just started")
    }
    private var listened: String {
        let episode = entry.item.recentEpisode
        let known = [entry.progress?.duration] + (episode.map { [$0.duration, $0.audioFile?.duration] } ?? [entry.item.media.duration])
        guard let duration = known.compactMap({ $0 }).first(where: { $0 > 0 }) else { return l10n("{0}% listened", Int((entry.progress?.fraction ?? 0) * 100)) }
        return l10n("{0} remaining", ShelfTime.describe(duration - (entry.progress?.currentTime ?? 0)))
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
    let entry: ShelfEntry
    /// Held separately for the same reason as in `BookCard`.
    private let title: String
    private let author: String
    init(entry: ShelfEntry) {
        self.entry = entry
        title = entry.item.shelfTitle; author = entry.item.shelfSubtitle
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if sizeCategory.isAccessibilityCategory { heading }
            HStack(spacing: 14) {
                BookArtwork(item: entry.item, catalog: entry.catalog, natural: true).frame(width: entry.item.media.readsOnly ? 56 : 64)
                VStack(alignment: .leading, spacing: 6) {
                    if !sizeCategory.isAccessibilityCategory { heading }
                    Text(author.isEmpty ? l10n("Unknown author") : author).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                        .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 1).fixedSize(horizontal: false, vertical: true)
                    ContinueProgress(entry: entry)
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
    var message = ""
    let symbol: String
    var loading = false
    var body: some View {
        VStack(spacing: heightClass == .compact ? 8 : 14) {
            if loading { ProgressView() }
            else if heightClass != .compact { Image(systemName: symbol).font(.largeTitle).foregroundColor(ShelfStyle.secondaryText).accessibilityHidden(true) }
            Text(title).font(.headline).multilineTextAlignment(.center)
            if !message.isEmpty { Text(message).font(.subheadline).foregroundColor(ShelfStyle.secondaryText).multilineTextAlignment(.center) }
        }.padding(.vertical, heightClass == .compact ? 10 : 28).frame(maxWidth: 520).frame(maxWidth: .infinity)
    }
}

/// Preserve the native bar contrast as covers and rows scroll underneath.
struct CatalogScrollEdge: ViewModifier {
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
