import SwiftUI

struct CatalogShelf: View {
    @Environment(\.bookFold) private var fold
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var connection: ConnectionStore
    @EnvironmentObject private var realtime: NativeRealtime
    @StateObject private var catalog: CatalogStore
    @AppStorage("previewListLayout") private var listLayout = false
    @State private var filterOptions = false
    @State private var addingPodcast = false
    @State private var libraryChooser = false
    @Environment(\.nativeStrings) private var l10n
    let listenNow: Bool
    init(api: APIClient, library: Library, filter: String? = nil, listenNow: Bool = false) {
        self.listenNow = listenNow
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
            .navigationTitle(listenNow ? l10n("Listen Now") : catalog.library.name)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !listenNow && heightClass != .compact {
                        Button { libraryChooser = true } label: { Label(l10n("Change library"), systemImage: "books.vertical") }.accessibilityLabel(l10n("Change library"))
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !listenNow { HStack(spacing: 0) {
                        Menu {
                            Button(l10n("Title A–Z")) { sort(.title, descending: false) }
                            Button(l10n("Title Z–A")) { sort(.title, descending: true) }
                            Button(l10n("Newest first")) { sort(.added, descending: true) }
                            Divider()
                            ForEach(CatalogSort.available(for: catalog.library.mediaType), id: \.self) { choice in Button(l10n(choice.name)) { sort(choice, descending: catalog.descending) } }
                            Button(l10n(catalog.descending ? "Ascending order" : "Descending order")) { sort(catalog.sort, descending: !catalog.descending) }
                        } label: { Image(systemName: "arrow.up.arrow.down").frame(width: 44, height: 44) }.accessibilityLabel(l10n("Sort library"))
                        Button { filterOptions = true } label: { Image(systemName: catalog.filter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill").frame(width: 44, height: 44) }.accessibilityLabel(l10n("Filter library"))
                    } }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        if !listenNow && heightClass == .compact {
                            Button(l10n("Change library")) { libraryChooser = true }
                        }
                        if catalog.library.mediaType == "podcast", case .content(let content) = catalog.state, content.user.canManagePodcasts {
                            Button(l10n("Add podcast")) { addingPodcast = true }
                        }
                        Button(l10n("Refresh")) { Task { await catalog.reload() } }
                    } label: { Image(systemName: "ellipsis") }.accessibilityLabel(l10n("Library actions"))
                }
            }.onAppear { Task { if case .loading = catalog.state { await catalog.reload() } else { await catalog.refreshProgressIfNeeded() } } }
            .onReceive(realtime.events) { event in catalog.receive(event) }
            .sheet(isPresented: $filterOptions) { CatalogFilterOptions(catalog: catalog, presented: $filterOptions) }
            .sheet(isPresented: $addingPodcast) { AddPodcast(catalog: catalog, presented: $addingPodcast) }
            .sheet(isPresented: $libraryChooser) { ShellLibraryChooser(presented: $libraryChooser) }

    }

    private var emptyShelf: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: catalog.filter == nil ? "books.vertical" : "line.3.horizontal.decrease.circle")
                    .font(.largeTitle).foregroundColor(ShelfStyle.accent).accessibilityHidden(true)
                Text(l10n(catalog.filter == nil ? "This library is empty. Add titles on your server, then refresh." : "No titles match this filter. Choose another filter to continue."))
                    .font(.headline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Button {
                    Task { await catalog.changeFilter(nil) }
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
                    HStack {
                        Text(l10n(listenNow ? "From your library" : catalog.library.mediaType == "podcast" ? "All podcasts" : "All books")).font(.title3.weight(.semibold))
                        if !listenNow { Text("\(content.total)").font(.subheadline).foregroundColor(ShelfStyle.secondaryText) }
                        Spacer()
                        if !listenNow { Button { NativeHaptic.impact("layout"); listLayout.toggle() } label: { Image(systemName: listLayout ? "square.grid.2x2" : "list.bullet").frame(minWidth: 44, minHeight: 44) }
                            .buttonStyle(PlainButtonStyle())
                            .accessibilityLabel(l10n(listLayout ? "Show covers" : "Show list")) }
                    }
                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(listenNow ? Array(content.items.prefix(6)) : content.items) { item in
                            NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content))) {
                                BookCard(item: item, catalog: catalog, listLayout: listLayout || sizeCategory.isAccessibilityCategory)
                            }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier("book-\(item.id)")
                                .background(CatalogMarker(bookID: item.id))
                                .onAppear {
                                    if !listenNow && item.id == content.items.last?.id { Task { await catalog.loadMore() } }
                                }
                        }
                    }.catalogTargets()
                    if !listenNow, let error = content.pageError {
                        RecoveryCard(message: error) { Task { await catalog.loadMore() } }
                    } else if !listenNow && content.hasMore {
                        ProgressView().frame(maxWidth: .infinity).padding(20)

                    }
                }.padding(20).frame(maxWidth: 1400).frame(maxWidth: .infinity)
                    .background(CatalogContentMarker())
                    .id(CatalogBoundary.content)
            }
        }.modifier(CatalogPosition(libraryComplete: libraryComplete))
            .modifier(CatalogScrollEdge(hasCarousel: fold == nil && !sizeCategory.isAccessibilityCategory))
            .modifier(PhonePage())
            .overlay(FacingPage {
                if case .content(let content) = catalog.state { highlights(content) }
            }, alignment: .trailing)
    }

    @ViewBuilder private func highlights(_ content: CatalogStore.Catalog) -> some View {
        if !content.continuing.isEmpty {
            Text(l10n("Continue listening")).font(.headline)
            if fold != nil {
                VStack(alignment: .leading, spacing: 16) { continuing(content) }
            } else if sizeCategory.isAccessibilityCategory {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 16) { continuing(content) }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 16) { continuing(content) }.padding(.horizontal, 20)
                }
                .padding(.horizontal, -20)
                .ignoresSafeArea(.container, edges: .horizontal)
            }
        }
        if listenNow && content.continuing.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label(l10n("Your next listen"), systemImage: "headphones").font(.title2.bold())
                Text(l10n("Choose a title from your library to start listening.")).foregroundColor(ShelfStyle.secondaryText)
            }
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

    private func continuing(_ content: CatalogStore.Catalog) -> some View {
        ForEach(content.continuing) { item in
            NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content))) {
                ContinueCard(item: item, catalog: catalog, progress: progress(item, content))
            }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier("continue-\(item.id)")
        }
    }

    @ViewBuilder private var groups: some View {
        if catalog.library.mediaType == "book" {
            NavigationLink(destination: AudioGroupList(catalog: catalog, kind: .collection)) {
                Label(l10n("Collections"), systemImage: "square.stack").frame(minHeight: 44)
            }
        }
        NavigationLink(destination: AudioGroupList(catalog: catalog, kind: .playlist)) {
            Label(l10n("Playlists"), systemImage: "music.note.list").frame(minHeight: 44)
        }
    }

    private func list(_ content: CatalogStore.Catalog) -> some View {
        ShelfList {
            if fold == nil && !content.continuing.isEmpty {
                Section(header: Text(l10n("Continue listening")).foregroundColor(ShelfStyle.secondaryText)) {
                    ForEach(content.continuing) { item in
                        NavigationLink(destination: BookDetails(item: item, catalog: catalog, progress: progress(item, content))) {
                            HStack(spacing: 14) {
                                BookArtwork(item: item, catalog: catalog).frame(width: 62)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.title).font(.body.weight(.semibold)).foregroundColor(.primary)
                                    Text(item.author.isEmpty ? l10n("Unknown author") : item.author).font(.subheadline).foregroundColor(ShelfStyle.secondaryText)
                                    ProgressView(value: progress(item, content)?.fraction ?? 0)
                                    Text(l10n("{0}% listened", Int((progress(item, content)?.fraction ?? 0) * 100))).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                                }
                            }.padding(.vertical, 6)
                        }.accessibilityIdentifier("continue-\(item.id)")
                    }
                }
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
                        BookCard(item: item, catalog: catalog, listLayout: true)
                    }.accessibilityIdentifier("book-\(item.id)")
                        .onAppear { if item.id == content.items.last?.id { Task { await catalog.loadMore() } } }
                }
                if let error = content.pageError { RecoveryCard(message: error) { Task { await catalog.loadMore() } } }
                else if content.hasMore { ProgressView().frame(maxWidth: .infinity).padding(20) }
            }
        }.overlay(FacingPage { highlights(content) }, alignment: .trailing)
    }

    private func sort(_ choice: CatalogSort, descending: Bool) {
        NativeHaptic.impact("sort")
        Task { await catalog.changeSort(choice, descending: descending) }
    }

    private func progress(_ item: LibraryItem, _ content: CatalogStore.Catalog) -> MediaProgress? {
        content.user.mediaProgress.first { $0.libraryItemId == item.id && $0.episodeId == nil }
    }
}

private extension View {
    @ViewBuilder func catalogTargets() -> some View {
        if #available(iOS 17, *) { scrollTargetLayout() } else { self }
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
    @State private var image: UIImage?
    @State private var request: Task<Void, Never>?
    private var pixelDimension: Int { sizeCategory.isAccessibilityCategory ? 1280 : 640 }
    var body: some View {
        RoundedRectangle(cornerRadius: 12).fill(image == nil ? appearance.card : .clear)
            .aspectRatio(1, contentMode: .fit)
            .overlay(Group {
                if let image { Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12)) }
                else {
                    VStack(spacing: 8) {
                        Image(systemName: item.mediaType == "podcast" ? "mic.fill" : "book.closed.fill").font(.title2)
                    }.foregroundColor(ShelfStyle.accent).padding(12)
                }
            })
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityHidden(true)
            .onAppear { if image == nil { loadArtwork() } }
            .onChange(of: pixelDimension) { _ in loadArtwork() }
            .onDisappear { request?.cancel(); request = nil }
    }
    private func loadArtwork() {
        request?.cancel(); image = nil
        let pixels = pixelDimension
        request = Task {
            let loaded = await catalog.artwork(for: item, maximumPixelDimension: pixels)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

struct BookCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.nativeStrings) private var l10n
    let item: LibraryItem
    let catalog: CatalogStore
    let listLayout: Bool
    /// `LibraryItem` equality compares ids only, so metadata edited elsewhere is held separately for SwiftUI to redraw it.
    private let title: String
    private let author: String
    init(item: LibraryItem, catalog: CatalogStore, listLayout: Bool) {
        self.item = item; self.catalog = catalog; self.listLayout = listLayout
        title = item.title; author = item.author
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
                HStack(spacing: 18) { BookArtwork(item: item, catalog: catalog).frame(width: 62); labels; Spacer() }
                    .padding(.vertical, 6)
            } else { VStack(alignment: .leading, spacing: 12) { BookArtwork(item: item, catalog: catalog); labels } }
        }
    }
    private var labels: some View {
        VStack(alignment: .leading, spacing: 5) {
            metadata(title, font: listLayout ? .body.weight(.semibold) : .subheadline.weight(.semibold), color: .primary)
            facts
        }
    }

    @ViewBuilder private var facts: some View {
        metadata(author.isEmpty ? l10n("Unknown author") : author, font: listLayout ? .subheadline : .caption, color: ShelfStyle.secondaryText)
        if let duration = item.media.duration { Text(ShelfTime.describe(duration).replacingOccurrences(of: " ", with: "\u{00A0}")).font(.caption).foregroundColor(ShelfStyle.secondaryText) }
    }
    private func metadata(_ value: String, font: Font, color: Color) -> some View {
        ZStack(alignment: .topLeading) {
            if !listLayout {
                Text("Ag\nAg").hidden().accessibilityHidden(true)
            }
            Text(value).foregroundColor(color).fixedSize(horizontal: false, vertical: true)
        }.font(font).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ContinueCard: View {
    @Environment(\.bookFold) private var fold
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.sizeCategory) private var sizeCategory
    let item: LibraryItem
    let catalog: CatalogStore
    let progress: MediaProgress?
    /// Held separately for the same reason as in `BookCard`.
    private let title: String
    private let author: String
    init(item: LibraryItem, catalog: CatalogStore, progress: MediaProgress?) {
        self.item = item; self.catalog = catalog; self.progress = progress
        title = item.title; author = item.author
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if sizeCategory.isAccessibilityCategory { heading }
            HStack(spacing: 14) {
                BookArtwork(item: item, catalog: catalog).frame(width: 64)
                VStack(alignment: .leading, spacing: 6) {
                    if !sizeCategory.isAccessibilityCategory { heading }
                    Text(author.isEmpty ? l10n("Unknown author") : author).font(.caption).foregroundColor(ShelfStyle.secondaryText).fixedSize(horizontal: false, vertical: true)
                    ProgressView(value: progress?.fraction ?? 0).accentColor(ShelfStyle.accent)
                    Text(l10n("{0}% listened", Int((progress?.fraction ?? 0) * 100))).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(16).frame(width: cardWidth).background(appearance.card).cornerRadius(18)
    }

    private var heading: some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundColor(.primary).fixedSize(horizontal: false, vertical: true)
    }

    private var cardWidth: CGFloat? {
        if fold != nil || sizeCategory.isAccessibilityCategory { return nil }
        guard let pageWidth else { return 285 }
        let available = max(0, pageWidth - 64)
        let pairWidth = (available - 16) / 2
        return pairWidth >= 250 ? pairWidth : available
    }
}

struct RecoveryCard: View {
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.nativeStrings) private var l10n
    let message: String
    let retry: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(l10n("Couldn't open this part of your library"), systemImage: "wifi.exclamationmark").font(.headline)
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
    let hasCarousel: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            GeometryReader { geometry in
                let insets = geometry.safeAreaInsets
                content.overlay(alignment: .bottom) {
                    CatalogBottomFade(insets: insets, background: appearance.background)
                }
                .overlay {
                    if hasCarousel {
                        // The carousel scrolls under either status column. Leave the cards at full
                        // contrast up to the safe edge, then soften only the art under native controls.
                        HStack(spacing: 0) {
                            sideFade(width: insets.leading, toward: .leading)
                            Spacer(minLength: 0)
                            sideFade(width: insets.trailing, toward: .trailing)
                        }
                        .ignoresSafeArea(.container, edges: .horizontal)
                        .allowsHitTesting(false)
                    }
                }
            }
        } else { content }
    }

    @ViewBuilder private func sideFade(width: CGFloat, toward edge: UnitPoint) -> some View {
        if width >= 44 {
            LinearGradient(stops: [
                .init(color: appearance.background.opacity(0), location: 0),
                .init(color: appearance.background.opacity(0.95), location: 0.28)
            ], startPoint: edge == .leading ? .trailing : .leading, endPoint: edge)
            .frame(width: width)
        }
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
