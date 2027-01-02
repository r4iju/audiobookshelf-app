import SwiftUI
import UIKit

struct BookDetails: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.bookFold) private var fold
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var serverQueue: NativePodcastQueue
    @EnvironmentObject private var readingStore: ReadingStore
    @State private var reader: ReadingSource?
    @EnvironmentObject private var localDownloads: NativeDownloads
    @EnvironmentObject private var player: ApplePlayback
    @EnvironmentObject private var migration: NativeMigrationStore
    @Environment(\.nativeStrings) private var l10n
    @EnvironmentObject private var realtime: NativeRealtime
    let item: LibraryItem
    let catalog: CatalogStore
    let progress: MediaProgress?
    let episode: Episode?
    @State private var expanded: LibraryItem?
    private enum DetailFailure {
        /// `unresolvedWrites`: the discard waits for the owner to confirm a server restart.
        case load(String), discard(String), unresolvedWrites(String)
        var message: String {
            switch self { case .load(let message), .discard(let message), .unresolvedWrites(let message): return message }
        }
    }
    @State private var error: DetailFailure?
    @State private var request: Task<Void, Never>?
    @State private var playAttempted = false
    @State private var mediaProgress: [MediaProgress] = []
    @AppStorage("previewEpisodeSort") private var episodeSort = "publishedAt"
    @AppStorage("previewEpisodeDescending") private var episodeDescending = true
    @State private var episodeFilter = "all"
    private enum ProgressConfirmation: String, Identifiable {
        case finish, discard, serverRestarted
        var id: String { rawValue }
    }
    @State private var progressConfirmation: ProgressConfirmation?
    /// Whether the server may still apply an earlier save of this title, so newer ones wait.
    @StateObject private var writesWaiting = WaitingWrites()
    /// Whether confirming the restart goes on to discard the progress.
    @State private var restartThenDiscard = true
    @State private var progressDiscarded = false
    @State private var progressBusy = false
    @State private var progressRequest: Task<Void, Never>?
    @State private var canManagePodcasts = false
    @State private var showingFeed = false
    @State private var downloads: [PodcastDownload] = []
    @State private var downloadRequest: Task<Void, Never>?
    private var requestedDownloads: Set<String> { serverQueue.pending(itemID: item.id) }
    @State private var detailRevision = UUID()
    private var book: LibraryItem { expanded ?? item }
    private var canListen: Bool {
        // Only authoritative, explicitly empty audio metadata excludes listening.
        // An unloaded catalog summary must still allow the existing playback request.
        episode != nil || !book.media.readsOnly
    }

    init(item: LibraryItem, catalog: CatalogStore, progress: MediaProgress?, episode: Episode? = nil) {
        self.item = item; self.catalog = catalog; self.progress = progress; self.episode = episode
    }

    init(entry: ShelfEntry) {
        self.init(item: entry.item, catalog: entry.catalog, progress: entry.progress, episode: entry.item.recentEpisode)
    }

    private func details(table: FoldSplit?) -> some View {
        ShelfList {
            Section {
                if let table {
                    // Keep the metadata on the upper display and start the actions below the division.
                    header(embedActions: false)
                        .padding(.vertical, 12)
                        .frame(minHeight: table.leading)
                        .padding(.bottom, table.gap)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                } else {
                    header(embedActions: regularActions)
                        .padding(.vertical, heightClass == .compact ? 0 : 12)
                        .buttonStyle(BorderlessButtonStyle())
                }
                if !regularActions || table != nil, book.mediaType != "podcast" || episode != nil { detailActions }
                if !showsNarrationInHeader { narration }
                if episode == nil {
                    ForEach(book.supplementaryEbooks.filter { ["pdf", "epub", "mobi", "azw3", "cbz", "cbr"].contains($0.ebook?.format ?? "") }) { file in
                        if let ebook = file.ebook {
                            VStack(alignment: .leading, spacing: 12) {
                                Button(l10n("Read {0}", file.metadata?.filename ?? l10n("supplementary PDF"))) {
                                    Task {
                                        do { reader = ReadingSource(account: try await catalog.api.currentAccount(), itemID: book.id, title: file.metadata?.filename ?? book.title, ebook: ebook, file: nil, fileID: file.ino) }
                                        catch { recordLoadFailure(error.localizedDescription) }
                                    }
                                }.buttonStyle(BorderlessButtonStyle())
                                DownloadControl(item: book, episode: nil, supplementaryID: file.ino, fileName: file.metadata?.filename ?? l10n("supplementary PDF"))
                            }
                        }
                    }
                }
            }.listRowBackground(Color.clear).modifier(HiddenRowSeparators())
            Group {
                if let error {
                    RecoveryCard(message: error.message) {
                        switch error {
                        case .load: load(monitorDownloads: true)
                        case .discard: discardProgress()
                        case .unresolvedWrites: askForRestart(thenDiscard: true)
                        }
                    }
                }
                if episode == nil, book.mediaType == "book" { RelatedBookLinks(item: book, catalog: catalog) }
                if episode != nil || book.mediaType == "book" {
                    if progressBusy { ProgressView(l10n("Saving your progress…")) }
                    if writesWaiting.waiting {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(l10n("An earlier save of this title's progress got no answer, and the server may still apply it over anything newer. Newer progress is kept on this device and sent once a server restart is confirmed.")).font(.callout).foregroundColor(ShelfStyle.secondaryText)
                            Button(l10n("Restart the server")) { askForRestart(thenDiscard: false) }.disabled(progressBusy).accessibilityIdentifier("restart-server")
                        }
                    }
                }
                if let error = player.error, player.itemID == book.id || playAttempted { Text(error).font(.callout).foregroundColor(.red) }
                if book.mediaType == "book" || episode != nil {
                    if let error = localDownloads.error { Text(error).foregroundColor(.red) }
                }
                if episode == nil { ItemServerActionsSection(itemID: book.id, catalog: catalog).buttonStyle(BorderlessButtonStyle()) }
                if let description = episode?.description ?? book.media.metadata.description, !description.isEmpty {
                    Section(header: Text(l10n(episode != nil ? "About this episode" : book.mediaType == "podcast" ? "About this podcast" : "About this book")).foregroundColor(ShelfStyle.secondaryText)) {
                        PlainDescription(html: description)
                    }
                }
                if book.mediaType == "podcast", episode == nil {
                    podcastEpisodes
                }
                if episode == nil, book.mediaType == "book" { publication }
                if let chapters = book.media.chapters, !chapters.isEmpty {
                    Section(header: Text(l10n("Chapters")).foregroundColor(ShelfStyle.secondaryText)) {
                        ForEach(chapters) { chapter in ChapterRow(title: chapter.title, duration: chapter.end - chapter.start) }
                    }
                }
            }.buttonStyle(BorderlessButtonStyle())
        }.overlay(FacingPage { BookArtwork(item: book, catalog: catalog, natural: true).frame(maxWidth: canListen ? .infinity : 360).frame(maxWidth: .infinity) }, alignment: .trailing)
    }

    @ViewBuilder private var detailPages: some View {
        if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            GeometryReader { geometry in
                let split = FoldSplit(geometry)
                let table = split?.horizontal == true ? split : nil
                details(table: table).givesTabsRoom()
                    .contentMargins(.top, table == nil ? nil : 0, for: .scrollContent)
                    .overlay(alignment: .bottom) {
                        CatalogBottomFade(insets: geometry.safeAreaInsets, background: appearance.background)
                    }
            }
        } else { details(table: nil).givesTabsRoom() }
    }

    var body: some View {
        detailPages
            .background(appearance.background).navigationTitle(l10n("Details")).navigationBarTitleDisplayMode(.inline)
            .onAppear { writesWaiting.activate(); load(monitorDownloads: true) }
            .onDisappear { request?.cancel(); progressRequest?.cancel(); downloadRequest?.cancel(); writesWaiting.stop() }
            .sheet(isPresented: $showingFeed) {
                FeedEpisodes(api: catalog.api, item: book, presented: $showingFeed) { change in
                    switch change {
                    case .requested(let episodes): try serverQueue.begin(itemID: item.id, episodes: episodes)
                    case .accepted: watchDownloads()
                    case .rejected(let episodes): try serverQueue.reject(itemID: item.id, episodes: episodes)
                    }
                }
            }
            .fullScreenCover(item: $reader, onDismiss: { if let ebook = readable { warmReader(ebook) } }) { source in EbookReader(source: source, api: catalog.api, store: readingStore) }
            .onDisappear { ReaderShell.discard() }
            .alert(item: $progressConfirmation) { confirmation in
                switch confirmation {
                case .finish:
                    return Alert(title: Text(l10n("Mark book finished?")), message: Text(l10n("Your saved progress will change when this book is marked finished.")), primaryButton: .default(Text(l10n("Mark finished"))) { applyFinished(true) }, secondaryButton: .cancel(Text(l10n("Cancel"))))
                case .discard:
                    return Alert(title: Text(l10n("Confirm")), message: Text(l10n(canListen ? "Reset the saved listening position for this book?" : "Reset your saved place in this book?")), primaryButton: .destructive(Text(l10n("Discard progress")), action: discardProgress), secondaryButton: .cancel(Text(l10n("Cancel"))))
                case .serverRestarted:
                    return Alert(title: Text(l10n("Restart the server now")), message: Text(l10n("Restart your server now, and confirm once it is running again. A restart before this message does not count, because the save that got no answer may have reached the server after it.")), primaryButton: .destructive(Text(l10n("Server restarted")), action: confirmRestart), secondaryButton: .cancel(Text(l10n("Cancel"))))
                }
            }
            .onChange(of: serverQueue.revision) { _ in if book.mediaType == "podcast", episode == nil, canManagePodcasts { watchDownloads() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in load(monitorDownloads: true) }
            .onReceive(realtime.events) { event in receive(event) }
            // A save made in the background, such as the player's on pause, can leave a write unknown while these are open.
            .onReceive(NotificationCenter.default.publisher(for: PublicationLedger.changed)) { _ in
                let appearance = writesWaiting.lifecycle
                Task { await refreshWaitingWrites(during: appearance) }
            }
    }

    @ViewBuilder private func header(embedActions: Bool) -> some View {
        if fold != nil {
            metadata(alignment: .leading)
        } else if regularActions {
            HStack(alignment: .top, spacing: 28) {
                BookArtwork(item: book, catalog: catalog, natural: true).frame(width: 200)
                VStack(alignment: .leading, spacing: 24) {
                    metadata(alignment: .leading)
                    if embedActions, book.mediaType != "podcast" || episode != nil { detailActions }
                }
            }
        } else if sizeCategory.isAccessibilityCategory {
            VStack(alignment: .leading, spacing: 12) {
                title
                HStack(alignment: .top, spacing: 16) {
                    BookArtwork(item: book, catalog: catalog, natural: true).frame(width: 72)
                    VStack(alignment: .leading, spacing: 8) { facts }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } else if heightClass == .compact {
            HStack(alignment: .top, spacing: 16) {
                BookArtwork(item: book, catalog: catalog, natural: true).frame(width: 76)
                metadata(alignment: .leading)
            }
        } else {
            VStack(spacing: 20) {
                BookArtwork(item: book, catalog: catalog, natural: true).frame(width: 184)
                metadata(alignment: .center)
            }.frame(maxWidth: .infinity)
        }
    }
    private var regularActions: Bool { fold == nil && sizeClass == .regular && !sizeCategory.isAccessibilityCategory }

    private var detailActions: some View {
        VStack(alignment: .leading, spacing: 16) {
            if canListen, book.mediaType != "podcast" || episode != nil {
                Button { NativeHaptic.impact("play"); playAttempted = true; Task { await player.start(item: book, episode: episode) } } label: {
                    Label {
                        Text(l10n((selectedProgress?.currentTime ?? 0) > 0 ? "Resume listening" : episode != nil ? "Start episode" : "Start listening"))
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: { Image(systemName: "play.fill").foregroundColor(.white) }
                        .font(.body.weight(.semibold)).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.nativeGlassButton(prominent: true).modifier(ShelfPrimaryTint()).disabled(player.preparing || progressBusy).accessibilityIdentifier("play-book")
            }
            readingAction
            VStack(alignment: .leading, spacing: 4) { secondaryDetailActions }.buttonStyle(BorderlessButtonStyle()).multilineTextAlignment(.leading)
            if let progress = selectedProgress, (progress.currentTime ?? 0) > 0 {
                VStack(alignment: .leading, spacing: 10) {
                    ProgressView(value: progress.fraction).accentColor(ShelfStyle.accent)
                    Text(l10n("{0} listened · {1}% complete", ShelfTime.describe(progress.currentTime ?? 0), Int(progress.fraction * 100))).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                }
            }
        }.frame(maxWidth: 560, alignment: .leading)
    }

    private var readable: EbookFile? {
        guard episode == nil, let ebook = book.media.ebookFile, ["pdf", "epub", "mobi", "azw3", "cbz", "cbr"].contains(ebook.format) else { return nil }
        return ebook
    }

    /// How far the book has been read: the place kept on this device when it is the newer one.
    private func readFraction(_ ebook: EbookFile) -> Double {
        let local = (catalog.owner ?? catalog.api.signIn?.account).flatMap { readingStore.position(account: $0, itemID: book.id, format: ebook.format) }
        guard let local, local.updatedAt >= selectedProgress?.lastUpdate ?? 0 else { return selectedProgress?.readingFraction ?? 0 }
        return local.fraction
    }

    private func warmReader(_ ebook: EbookFile) { if ["epub", "mobi", "azw3"].contains(ebook.format) { ReaderShell.prepare() } }

    @ViewBuilder private var readingAction: some View {
        if let ebook = readable {
            let fraction = readFraction(ebook)
            let started = fraction > 0 && selectedProgress?.isFinished != true
            let button = Button {
                NativeHaptic.impact("read")
                Task {
                    do { reader = ReadingSource(account: try await catalog.api.currentAccount(), itemID: book.id, title: book.title, ebook: ebook, file: nil, progressGeneration: book.progressGeneration) }
                    catch { recordLoadFailure(error.localizedDescription) }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "book.fill").accessibilityHidden(true)
                    Text(canListen ? l10n("Read {0}", ebook.format.uppercased()) : l10n(started ? "Continue reading" : "Read")).fixedSize(horizontal: false, vertical: true)
                }
                    .font(.body.weight(.semibold)).padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 44)
            }.accessibilityIdentifier("read-book").onAppear { if reader == nil { warmReader(ebook) } }
            if canListen { button.nativeGlassButton() }
            else { button.foregroundColor(.white).nativeGlassButton(prominent: true).modifier(ShelfPrimaryTint()) }
            if fraction > 0 {
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: fraction).accentColor(ShelfStyle.accent).accessibilityHidden(true)
                    Text(l10n("{0}% read", MediaProgress.readPercent(fraction))).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                }
            }
        }
    }

    @ViewBuilder private var publication: some View {
        let details = book.media.metadata
        let size = readable?.metadata?.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        let rows = [("Format", readable?.format.uppercased()), ("File size", size), ("Published", details.year), ("Publisher", details.publisher), ("Language", details.language.map(languageName))]
            .compactMap { title, value in value.flatMap { $0.isEmpty ? nil : (title: title, value: $0) } }
        if !rows.isEmpty {
            Section(header: Text(l10n("Details")).foregroundColor(ShelfStyle.secondaryText)) {
                ForEach(rows, id: \.title) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(l10n(row.title)).foregroundColor(ShelfStyle.secondaryText)
                        Spacer(minLength: 0)
                        Text(row.value).multilineTextAlignment(.trailing)
                    }.font(.subheadline).padding(.vertical, 4).accessibilityElement(children: .combine)
                }
            }
        }
    }

    /// Books often name their language by code.
    private func languageName(_ value: String) -> String {
        guard value.range(of: "^[A-Za-z]{2,3}([-_][A-Za-z0-9]+)*$", options: .regularExpression) != nil else { return value }
        return l10n.language.locale.localizedString(forIdentifier: value) ?? value
    }

    @ViewBuilder private var secondaryDetailActions: some View {
        if episode != nil || book.mediaType == "book" {
            DownloadControl(item: book, episode: episode, ebookFormat: episode == nil ? book.media.ebookFile?.format : nil)
            Button(action: toggleFinished) {
                Text(l10n(selectedProgress?.isFinished == true ? "Mark unfinished" : "Mark finished")).frame(minHeight: 44)
            }.disabled(progressBusy)
            if let progress = selectedProgress, (progress.progress ?? 0) > 0 || (progress.ebookProgress ?? 0) > 0 {
                if #available(iOS 15, *) {
                    Button(role: .destructive) {
                        NativeHaptic.impact("discard-progress")
                        progressConfirmation = .discard
                    } label: {
                        Text(l10n("Discard progress")).frame(minHeight: 44)
                            .foregroundColor(colorScheme == .dark ? .red : Color(red: 0.73, green: 0.09, blue: 0.11))
                    }.disabled(progressBusy).accessibilityIdentifier("discard-progress")
                } else {
                    Button(l10n("Discard progress")) { NativeHaptic.impact("discard-progress"); progressConfirmation = .discard }
                        .foregroundColor(.red).disabled(progressBusy).accessibilityIdentifier("discard-progress")
                }
            }
        }
    }

    private func metadata(alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 8) {
            title
            facts
        }.multilineTextAlignment(alignment == .center ? .center : .leading)
            .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
    }

    private var title: some View {
        Text(episode?.title ?? book.title).font(.title2.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var facts: some View {
        if episode != nil { Text(book.title).font(.subheadline).foregroundColor(ShelfStyle.secondaryText) }
        Text(book.author.isEmpty ? l10n("Unknown author") : book.author).font(.subheadline).foregroundColor(ShelfStyle.secondaryText)
        if canListen, let duration = listeningDuration { Label(ShelfTime.describe(duration), systemImage: "headphones").font(.subheadline) }
        if !canListen {
            let summary = [readable?.format.uppercased(), book.media.metadata.year].compactMap { $0 }.joined(separator: " · ")
            if !summary.isEmpty { Text(summary).font(.footnote).foregroundColor(ShelfStyle.secondaryText) }
        }
        if showsNarrationInHeader { narration }
    }

    private var showsNarrationInHeader: Bool {
        heightClass != .compact && !(sizeClass == .compact && sizeCategory.isAccessibilityCategory)
    }

    @ViewBuilder private var narration: some View {
        if let narrators = book.media.metadata.narrators, !narrators.isEmpty {
            Text(l10n("Narrated by {0}", narrators.joined(separator: ", "))).font(.footnote).foregroundColor(ShelfStyle.secondaryText)
        }
    }

    private func toggleFinished() {
        guard !progressBusy else { return }
        NativeHaptic.impact("toggle-finished")
        let finished = selectedProgress?.isFinished != true
        let livePosition = player.itemID == book.id && player.episodeID == nil ? player.currentTime : 0
        if episode == nil, finished, (selectedProgress?.currentTime ?? 0) > 0 || (selectedProgress?.ebookProgress ?? 0) > 0 || livePosition > 0 {
            progressConfirmation = .finish
        } else { applyFinished(finished) }
    }
    private func applyFinished(_ finished: Bool) {
        guard !progressBusy else { return }
        let appearance = writesWaiting.lifecycle
        request?.cancel()
        detailRevision = UUID()
        progressBusy = true
        clearLoadFailure()
        progressRequest = Task {
            defer { progressBusy = false }
            do {
                let epoch = book.progressGenerations?[episode?.id ?? ""] ?? book.progressGeneration
                let user = try await player.setFinished(itemID: book.id, episodeID: episode?.id, finished: finished, progressGeneration: epoch)
                guard !Task.isCancelled else { return }
                mediaProgress = user.mediaProgress
                catalog.applyProgress(user)
            } catch {
                if !Task.isCancelled { recordLoadFailure(ConnectionStore.recovery(for: error)) }
                await refreshWaitingWrites(during: appearance)
            }
        }
    }

    private func discardProgress() {
        guard !progressBusy else { return }
        request?.cancel()
        detailRevision = UUID()
        progressBusy = true
        error = nil
        progressRequest = Task {
            defer { progressBusy = false }
            do {
                let account = try await catalog.api.currentAccount()
                let user = try await migration.resetProgress(account: account, itemID: book.id, episodeID: episode?.id)
                guard !Task.isCancelled else { return }
                progressDiscarded = true
                mediaProgress = user.mediaProgress
                catalog.discardProgress(user, itemID: book.id, episodeID: episode?.id)
                expanded = try await catalog.api.item(id: book.id)
            } catch is ApplePlayback.UnresolvedProgressWrites {
                if !Task.isCancelled { self.error = .unresolvedWrites(l10n("Progress was kept. An earlier save of this title's progress got no answer, and the server may still apply it, which would bring the progress back. Try again to be guided through a server restart.")) }
            } catch { if !Task.isCancelled { self.error = .discard(ConnectionStore.recovery(for: error)) } }
        }
    }

    /// The restart is asked for before the alert shows, so a restart before it does not count.
    private func askForRestart(thenDiscard: Bool) {
        guard !progressBusy else { return }
        Task {
            do {
                try player.requestServerRestart(account: try await catalog.api.currentAccount())
                restartThenDiscard = thenDiscard
                progressConfirmation = .serverRestarted
            } catch { self.error = .discard(ConnectionStore.recovery(for: error)) }
        }
    }

    private func confirmRestart() {
        guard !progressBusy else { return }
        let appearance = writesWaiting.lifecycle
        Task {
            do {
                try player.confirmServerRestarted(account: try await catalog.api.currentAccount())
                if restartThenDiscard { discardProgress(); return }
                // Sends what waited.
                await player.restoreListening()
                readingStore.sync(api: catalog.api)
                await refreshWaitingWrites(during: appearance)
                load()
            } catch { self.error = .discard(ConnectionStore.recovery(for: error)) }
        }
    }

    private func refreshWaitingWrites(during appearance: UUID?) async {
        await writesWaiting.refresh(api: catalog.api, ledger: player.publications, owner: catalog.owner, itemID: book.id, episodeID: episode?.id, during: appearance)
    }

    // After a discard the progress this view was opened with is stale.
    private var selectedProgress: MediaProgress? {
        mediaProgress.first { $0.libraryItemId == book.id && $0.episodeId == episode?.id } ?? (progressDiscarded ? nil : progress)
    }
    private var listeningDuration: Double? {
        if let episode { return episode.duration ?? episode.audioFile?.duration }
        return book.media.duration
    }
    private func progress(for episode: Episode) -> MediaProgress? {
        mediaProgress.first { $0.libraryItemId == book.id && $0.episodeId == episode.id }
    }
    private var visibleEpisodes: [Episode] {
        (book.media.episodes ?? []).filter { episode in
            let progress = progress(for: episode)
            switch episodeFilter {
            case "complete": return progress?.isFinished == true
            case "incomplete": return progress?.isFinished != true
            case "inProgress": return progress != nil && progress?.isFinished != true
            case "downloaded": return localDownloads.visible.contains { $0.media.libraryItemID == book.id && $0.media.episodeID == episode.id && $0.state == .ready }
            default: return true
            }
        }.sorted { left, right in
            func value(_ episode: Episode) -> String {
                switch episodeSort {
                case "title": return episode.title
                case "season": return episode.season ?? ""
                case "episode": return episode.episode ?? ""
                case "filename": return episode.audioFile?.metadata?.filename ?? ""
                default: return String(episode.publishedAt ?? 0)
                }
            }
            let comparison = value(left).localizedStandardCompare(value(right))
            if comparison == .orderedSame { return left.id < right.id }
            return comparison == (episodeDescending ? .orderedDescending : .orderedAscending)
        }
    }
    private var podcastEpisodes: some View {
        Group {
        Section(header: Text(l10n("Episodes")).foregroundColor(ShelfStyle.secondaryText)) {
            HStack {
                Spacer()
                Menu {
                    ForEach([("Published date", "publishedAt"), ("Title", "title"), ("Season", "season"), ("Episode number", "episode"), ("Filename", "filename")], id: \.1) { choice in
                        Button(l10n(choice.0)) { NativeHaptic.impact("sort"); episodeSort = choice.1 }
                    }
                    Button(l10n(episodeDescending ? "Ascending order" : "Descending order")) { NativeHaptic.impact("sort"); episodeDescending.toggle() }
                } label: { Image(systemName: "arrow.up.arrow.down") }.accessibilityLabel(l10n("Sort episodes"))
                Menu {
                    Button(l10n("All episodes")) { NativeHaptic.impact("filter"); episodeFilter = "all" }
                    Button(l10n("Incomplete")) { NativeHaptic.impact("filter"); episodeFilter = "incomplete" }
                    Button(l10n("In progress")) { NativeHaptic.impact("filter"); episodeFilter = "inProgress" }
                    Button(l10n("Complete")) { NativeHaptic.impact("filter"); episodeFilter = "complete" }
                    Button(l10n("Downloaded")) { NativeHaptic.impact("filter"); episodeFilter = "downloaded" }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }.accessibilityLabel(l10n("Filter episodes"))
            }
            if canManagePodcasts, book.media.metadata.feedUrl?.isEmpty == false {
                Button { showingFeed = true } label: { Label(l10n("Feed episodes"), systemImage: "dot.radiowaves.left.and.right") }
            }
        }
        if !downloads.isEmpty || serverQueue.error != nil || serverQueue.hasUnsavedResults || !serverQueue.failures(itemID: item.id).isEmpty || !requestedDownloads.isEmpty {
            Section(header: Text(l10n("Server downloads")).foregroundColor(ShelfStyle.secondaryText), footer: Text(l10n("Episodes downloaded on your server appear in this library. Device downloads are managed in Downloads."))) {
            ForEach(downloads) { download in
                VStack(alignment: .leading, spacing: 6) {
                    Text(download.episodeDisplayTitle ?? l10n("Podcast episode")).font(.headline)
                    Label(l10n(download.failed ? "Failed" : download.isFinished ? "Ready" : "Downloading on server"), systemImage: download.failed ? "exclamationmark.triangle" : download.isFinished ? "checkmark.circle" : "arrow.down.circle").font(.callout).foregroundColor(ShelfStyle.secondaryText)
                }
            }
            if let error = serverQueue.error { Text(error).font(.caption).foregroundColor(.red) }
            if serverQueue.hasUnsavedResults { Button(l10n("Retry saving download results"), action: serverQueue.retrySavingResults) }
            ForEach(serverQueue.failures(itemID: item.id)) { failure in
                VStack(alignment: .leading, spacing: 6) {
                    Text(failure.title).font(.headline)
                    Label(l10n("Failed"), systemImage: "exclamationmark.triangle").font(.callout).foregroundColor(ShelfStyle.secondaryText)
                }
            }
            if !serverQueue.failures(itemID: item.id).isEmpty { Button(l10n("Retry failed episodes")) { showingFeed = true } }
            if !requestedDownloads.isEmpty {
                Text(l10n("Your server is preparing {0} episode download(s)", requestedDownloads.count)).font(.caption).foregroundColor(ShelfStyle.secondaryText).accessibilityIdentifier("server-download-pending")
                Button(l10n("Refresh downloads"), action: watchDownloads)
            }
            }
        }
        let episodes = visibleEpisodes
        Section(header: Text(l10n("Episode list")).foregroundColor(ShelfStyle.secondaryText)) {
            if episodes.isEmpty { CatalogStatus(title: l10n("No episodes found"), message: book.title, symbol: "waveform") }
            ForEach(episodes) { episode in
                NavigationLink(destination: BookDetails(item: book, catalog: catalog, progress: progress(for: episode), episode: episode)) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(episode.title).font(.headline).foregroundColor(.primary)
                        HStack {
                            if let published = episode.publishedAt { Text(Date(timeIntervalSince1970: published / 1000), style: .date) }
                            if let duration = episode.duration { Text(ShelfTime.describe(duration)) }
                        }.font(.caption).foregroundColor(ShelfStyle.secondaryText)
                        if let progress = progress(for: episode) {
                            ProgressView(value: progress.fraction).accentColor(ShelfStyle.accent)
                            Text(progress.isFinished == true ? l10n("Finished") : l10n("{0} listened", ShelfTime.describe(progress.currentTime ?? 0))).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                }.accessibilityIdentifier("episode-\(episode.id)")
            }
        }
        }
    }

    private func clearLoadFailure() {
        if case .load? = error { error = nil }
    }

    private func recordLoadFailure(_ message: String) {
        switch error { case .discard?, .unresolvedWrites?: return; default: break }
        error = .load(message)
    }

    private func watchDownloads() {
        downloadRequest?.cancel()
        downloadRequest = Task {
            do {
                while !Task.isCancelled {
                    let owner = try await catalog.api.currentAccount()
                    async let queue = catalog.api.podcastDownloads(itemID: book.id)
                    async let detail = catalog.api.item(id: book.id)
                    let (jobs, value) = try await (queue, detail)
                    guard !Task.isCancelled, try await catalog.api.currentAccount() == owner else { return }
                    downloads = jobs.filter { !$0.failed }
                    for job in jobs where job.failed { try serverQueue.receiveFailure(itemID: item.id, job: job) }
                    expanded = value
                    try serverQueue.reconcile(itemID: item.id, episodes: value.media.episodes ?? [])
                    if requestedDownloads.isEmpty, jobs.allSatisfy({ $0.isFinished || $0.failed }) { return }
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                }
            } catch { if !Task.isCancelled { recordLoadFailure(ConnectionStore.recovery(for: error)) } }
        }
    }

    private func receive(_ event: NativeRealtime.Event) {
        switch event.change {
        case .authenticated: load(monitorDownloads: true, for: event)
        case .user: load(for: event)
        case .progress(let itemID, _, _) where itemID == book.id: load(for: event)
        case .itemsUpdated(let items) where items.contains(where: { $0.id == book.id }): load(for: event)
        default: break
        }
    }

    /// `event` is the realtime change that asked for this load; nothing is fetched or shown unless the catalog owns it.
    private func load(monitorDownloads: Bool = false, for event: NativeRealtime.Event? = nil) {
        guard !progressBusy, event.map(catalog.owns) != false else { return }
        request?.cancel()
        let appearance = writesWaiting.lifecycle
        let revision = UUID()
        detailRevision = revision
        request = Task {
            do {
                let owner = try await catalog.api.currentAccount()
                async let detail = catalog.api.item(id: item.id)
                async let account = catalog.api.me()
                let (value, user) = try await (detail, account)
                guard !Task.isCancelled, detailRevision == revision, try await catalog.api.currentAccount() == owner, event.map(catalog.owns) != false else { return }
                expanded = value
                mediaProgress = user.mediaProgress
                await refreshWaitingWrites(during: appearance)
                canManagePodcasts = user.canManagePodcasts
                if book.mediaType == "podcast", episode == nil {
                    try serverQueue.adoptLegacy(itemID: item.id)
                    try serverQueue.reconcile(itemID: item.id, episodes: book.media.episodes ?? [])
                }
                clearLoadFailure()
                if monitorDownloads, book.mediaType == "podcast", episode == nil, canManagePodcasts { watchDownloads() }
            } catch {
                guard !Task.isCancelled, detailRevision == revision, event.map(catalog.owns) != false else { return }
                recordLoadFailure(ConnectionStore.recovery(for: error))
            }
        }
    }
}

struct ChapterRow: View {
    let title: String
    let duration: Double
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).font(.body)
            Spacer(minLength: 0)
            Text(ShelfTime.describe(duration)).font(.subheadline.monospacedDigit()).foregroundColor(ShelfStyle.secondaryText)
        }.padding(.vertical, 8).accessibilityElement(children: .combine)
    }
}

struct HiddenRowSeparators: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 15, *) { content.listRowSeparator(.hidden) } else { content }
    }
}

/// A view of its own, so the markup is only stripped again when the description changes.
private struct PlainDescription: View {
    let html: String
    var body: some View {
        Text(Self.plain(html)).font(.body).lineSpacing(5).foregroundColor(ShelfStyle.secondaryText).frame(maxWidth: 720, alignment: .leading)
    }
    private static func plain(_ html: String) -> String {
        var value = html.replacingOccurrences(of: "(?i)<br\\s*/?>|</p>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, replacement) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            value = value.replacingOccurrences(of: entity, with: replacement)
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
