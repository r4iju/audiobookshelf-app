import SwiftUI

struct DownloadsView: View {
    @AppStorage(AppleNetworkPolicy.downloadsKey) private var downloadPolicy = AppleNetworkPolicy.read(AppleNetworkPolicy.downloadsKey)
    var openLibrary: (() -> Void)? = nil
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var player: ApplePlayback
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        let entries = downloads.visible
        let saved = entries.filter { $0.state == .ready }
        let unfinished = entries.filter { $0.state != .ready }
        NativeNavigation {
            ShelfList {
                if !downloads.preparing.isEmpty { PreparingDownload() }
                else if entries.isEmpty {
                    VStack(spacing: 0) {
                        CatalogStatus(title: l10n("No downloads yet"), message: l10n("Save books or episodes from your library to use them offline."), symbol: "arrow.down.circle")
                        if let openLibrary {
                            Button(action: openLibrary) {
                                Label(l10n("Library"), systemImage: "books.vertical").frame(minHeight: 44)
                            }.nativeGlassButton()
                        }
                    }
                }
                if let error = downloads.error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundColor(.red) }
                }
                if !unfinished.isEmpty {
                    Section(header: Text(l10n("In progress")).foregroundColor(ShelfStyle.secondaryText)) {
                        // A running download has its own cancel button, which keeps files that are already saved.
                        ForEach(unfinished) { entry in UnfinishedDownload(entry: entry).deleteDisabled(entry.state == .queued) }
                            .onDelete { remove($0, from: unfinished) }
                    }
                }
                if !saved.isEmpty {
                    Section(header: Text(l10n("Saved on this device")).foregroundColor(ShelfStyle.secondaryText)) {
                        ForEach(saved) { entry in
                            NavigationLink(destination: OfflineDetails(entry: entry)) {
                                DownloadHeading(entry: entry) { SavedLabel(size: downloads.size(of: entry)) }
                            }.accessibilityIdentifier("offline-" + entry.media.libraryItemID + (entry.supplementaryID.map { "-" + $0 } ?? ""))
                        }.onDelete { remove($0, from: saved) }
                    }
                }
                InlinePageContent { Section { network } }
            }.overlay(FacingPage {
                Text(l10n("Saved on this device")).font(.title2.bold())
                HStack {
                    Label(l10n("Available offline"), systemImage: "checkmark.circle")
                    Spacer()
                    Text(String(saved.count)).font(.headline)
                }.accessibilityElement(children: .combine)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text(l10n("Use cellular data?")).font(.headline)
                    Text(l10n(downloadPolicy == .never ? "Wi-Fi only" : downloadPolicy.title))
                        .foregroundColor(ShelfStyle.secondaryText)
                }
                network
            }, alignment: .trailing)
                .listStyle(InsetGroupedListStyle()).buttonStyle(BorderlessButtonStyle()).givesTabsRoom().navigationTitle(l10n("Downloads")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { if openLibrary == nil { Button(l10n("Done")) { downloads.presented = false } } } }
        }.onAppear { downloads.refresh() }.nativeLocalization()
    }

    private var network: some View {
        NavigationLink(destination: NativeNetworkSettings()) {
            Label(l10n("Network preferences"), systemImage: "network").frame(minHeight: 44)
        }
    }

    private func remove(_ offsets: IndexSet, from entries: [NativeDownloads.Entry]) {
        NativeHaptic.impact("delete-local")
        let removed = offsets.map { entries[$0] }
        Task { for entry in removed { await downloads.remove(entry, player: player) } }
    }
}

/// Starts, follows, stops, retries and removes the download of one title where the title is shown.
struct DownloadControl: View {
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var player: ApplePlayback
    @Environment(\.nativeStrings) private var l10n
    let item: LibraryItem
    let episode: Episode?
    var supplementaryID: String? = nil
    /// Passed separately, because items with the same id are equal and SwiftUI would skip the update that adds an ebook.
    var ebookFormat: String? = nil
    /// Names a supplementary file, of which a title can have several.
    var fileName: String? = nil

    var body: some View {
        let request = NativeDownloads.Request(itemID: item.id, episodeID: episode?.id, supplementaryID: supplementaryID)
        let entry = downloads.entry(for: request)
        Group {
            if downloads.preparing.contains(request) {
                PreparingDownload()
            } else if let entry, entry.state != .ready {
                VStack(alignment: .leading, spacing: 4) {
                    if entry.state == .queued { RunningDownload(entry: entry) }
                    else { StoppedDownload(entry: entry) }
                }.padding(.vertical, 6)
            } else if let entry {
                VStack(alignment: .leading, spacing: 4) {
                    Menu {
                        Button { NativeHaptic.impact("delete-local"); Task { await downloads.remove(entry, player: player) } } label: {
                            Label(l10n("Remove download"), systemImage: "trash")
                        }
                    } label: {
                        HStack(spacing: 8) {
                            SavedLabel(size: downloads.size(of: entry), font: .body)
                            Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundColor(ShelfStyle.secondaryText).accessibilityHidden(true)
                        }.frame(minHeight: 44)
                    }
                        .accessibilityLabel([l10n("Available offline"), fileName, FileSize.describe(downloads.size(of: entry))].compactMap { $0 }.joined(separator: ", "))
                    // The server got an ebook after the audio was saved.
                    if entry.ebook == nil, let ebookFormat {
                        start(l10n("Download {0}", ebookFormat.uppercased()))
                    }
                }
            } else {
                start(fileName.map { l10n("Download {0}", $0) } ?? l10n("Download for offline"))
            }
        }.buttonStyle(BorderlessButtonStyle())
    }

    private func start(_ title: String) -> some View {
        Button {
            NativeHaptic.impact("download")
            Task { await downloads.enqueue(item: item, episode: episode, supplementaryID: supplementaryID) }
        } label: { Text(title).multilineTextAlignment(.leading).frame(minHeight: 44) }
    }
}

private struct PreparingDownload: View {
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        HStack(spacing: 10) { ProgressView(); Text(l10n("Preparing…")) }
            .foregroundColor(ShelfStyle.secondaryText).frame(minHeight: 44)
    }
}

private struct UnfinishedDownload: View {
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var player: ApplePlayback
    @Environment(\.nativeStrings) private var l10n
    let entry: NativeDownloads.Entry
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DownloadHeading(entry: entry) { EmptyView() }
            if entry.state == .queued { RunningDownload(entry: entry) }
            else { StoppedDownload(entry: entry) }
            if entry.audioAvailable {
                NavigationLink(destination: OfflineDetails(entry: entry)) { DownloadActionText(l10n("Play offline")) }
                    .accessibilityIdentifier("offline-audio-" + entry.media.libraryItemID)
            }
            if entry.state != .queued {
                Button { NativeHaptic.impact("delete-local"); Task { await downloads.remove(entry, player: player) } } label: { DownloadActionText(l10n("Remove download")) }
                    .foregroundColor(.red)
            }
        }.padding(.vertical, 8).buttonStyle(BorderlessButtonStyle())
    }
}

/// Observes the running transfers itself, so nothing around it redraws while bytes arrive.
private struct RunningDownload: View {
    @EnvironmentObject private var downloads: NativeDownloads
    let entry: NativeDownloads.Entry
    var body: some View { TransferProgress(transfers: downloads.transfers, entry: entry) }
}

private struct TransferProgress: View {
    @ObservedObject var transfers: DownloadTransfers
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var player: ApplePlayback
    @Environment(\.nativeStrings) private var l10n
    let entry: NativeDownloads.Entry
    var body: some View {
        let transfer = downloads.transfer(for: entry)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if let percent = percent(transfer) { ProgressView(value: Double(percent), total: 100).accentColor(ShelfStyle.accent) }
                else if transfer.activity == .downloading { ProgressView() }
                Text(status(transfer)).font(.subheadline.monospacedDigit())
                if let detail = detail(transfer) {
                    Text(detail).font(.caption.monospacedDigit()).foregroundColor(ShelfStyle.secondaryText)
                }
            }.accessibilityElement(children: .combine).accessibilityIdentifier("download-progress")
            Button { NativeHaptic.impact("download"); Task { await downloads.stop(entry, player: player) } } label: {
                Image(systemName: "xmark.circle.fill").font(.title2).foregroundColor(ShelfStyle.secondaryText)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel(l10n("Cancel download"))
        }
    }

    private func percent(_ transfer: NativeDownloads.Transfer) -> Int? { transfer.fraction.map { Int($0 * 100) } }
    private func status(_ transfer: NativeDownloads.Transfer) -> String {
        switch transfer.activity {
        case .downloading: return percent(transfer).map { l10n("Downloading {0}%", $0) } ?? l10n("Downloading")
        case .queued: return l10n("Queued")
        case .waitingForWiFi: return l10n("Waiting for Wi-Fi")
        case .waitingForConnection: return l10n("Waiting for a connection")
        }
    }
    private func detail(_ transfer: NativeDownloads.Transfer) -> String? {
        if let total = transfer.total { return l10n("{0} of {1}", FileSize.describe(transfer.received), FileSize.describe(total)) }
        if entry.parts.count > 1, transfer.fraction != nil { return l10n("{0} of {1} files saved", entry.finished.count, entry.parts.count) }
        return transfer.received > 0 ? FileSize.describe(transfer.received) : nil
    }
}

private struct StoppedDownload: View {
    @EnvironmentObject private var downloads: NativeDownloads
    @Environment(\.nativeStrings) private var l10n
    let entry: NativeDownloads.Entry
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: entry.state == .failed ? "exclamationmark.triangle" : "pause.circle").accessibilityHidden(true)
            Text(entry.error ?? l10n(entry.state.rawValue.capitalized)).fixedSize(horizontal: false, vertical: true)
        }.font(.callout).foregroundColor(ShelfStyle.secondaryText)
        if entry.parts.count > 1 {
            Text(l10n("{0} of {1} files saved", entry.finished.count, entry.parts.count)).font(.caption).foregroundColor(ShelfStyle.secondaryText)
        }
        Button { NativeHaptic.impact("download"); Task { await downloads.retry(entry) } } label: { DownloadActionText(l10n("Retry download")) }
    }
}

private struct SavedLabel: View {
    @Environment(\.nativeStrings) private var l10n
    let size: Int64
    var font = Font.caption
    var body: some View {
        // A Label takes the list's wide icon column, which pushes the text away from the other lines of the row.
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "checkmark.circle.fill").foregroundColor(ShelfStyle.accent).accessibilityHidden(true)
            Text(l10n("Available offline") + " · " + FileSize.describe(size))
                .foregroundColor(ShelfStyle.secondaryText).multilineTextAlignment(.leading)
        }.font(font)
    }
}

private enum FileSize {
    static func describe(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

private struct DownloadHeading<Detail: View>: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let entry: NativeDownloads.Entry
    var titleFont = Font.headline
    var artworkWidth: CGFloat = 56
    @ViewBuilder let detail: () -> Detail
    var body: some View {
        if sizeCategory.isAccessibilityCategory {
            VStack(alignment: .leading, spacing: 10) { artwork; text }
        } else {
            HStack(spacing: 14) { artwork; text }
        }
    }
    private var artwork: some View { DownloadArtwork(entry: entry).frame(width: artworkWidth, height: artworkWidth) }
    private var text: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.media.title).font(titleFont).foregroundColor(.primary)
            if !entry.media.author.isEmpty { Text(entry.media.author).font(.subheadline).foregroundColor(ShelfStyle.secondaryText) }
            detail()
        }.fixedSize(horizontal: false, vertical: true)
    }
}

/// The cover saved with the download, so it also shows without a connection.
private struct DownloadArtwork: View {
    @EnvironmentObject private var downloads: NativeDownloads
    @Environment(\.shelfAppearance) private var appearance
    let entry: NativeDownloads.Entry
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            appearance.card
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            else { Image(systemName: entry.media.mediaType == "podcast" ? "mic.fill" : "book.closed.fill").font(.title2).foregroundColor(ShelfStyle.accent) }
        }.clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
            .onAppear(perform: load).onReceive(downloads.coverSaved) { id in if id == entry.id { load() } }
            // Covers are not saved ahead over cellular when downloads are not allowed there.
            .onChange(of: downloads.connection) { connection in if connection == .cellular { load() } }
    }
    private func load() {
        guard image == nil else { return }
        Task {
            guard let data = await downloads.cover(for: entry) else { return }
            image = await ArtworkImage.decode(data, maximumPixelDimension: 400)
        }
    }
}

private struct OfflineDetails: View {
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var player: ApplePlayback
    @EnvironmentObject private var readingStore: ReadingStore
    @State private var reader: ReadingSource?
    @Environment(\.presentationMode) private var presentation
    @Environment(\.sizeCategory) private var sizeCategory
    let entry: NativeDownloads.Entry
    @State private var error: String?
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        ShelfList {
            Section {
                DownloadHeading(entry: entry, titleFont: .title2.bold(), artworkWidth: 96) { if !sizeCategory.isAccessibilityCategory { savedLabel } }
                    .padding(.vertical, 8)
                if !entry.tracks.isEmpty {
                    Button {
                        NativeHaptic.impact("play")
                        do {
                            let audio = try downloads.audio(entry)
                            Task { await player.startOffline(audio); if player.offlineID == entry.id { downloads.presented = false } }
                        } catch { self.error = error.localizedDescription }
                    } label: {
                        Label { Text(l10n("Play offline")).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "play.fill").foregroundColor(.white) }
                            .font(.body.weight(.semibold)).padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 44)
                    }.nativeGlassButton(prominent: true).modifier(ShelfPrimaryTint())
                }
                if let ebook = entry.ebook, entry.ebookAvailable, ["pdf", "epub", "mobi", "azw3", "cbz", "cbr"].contains(ebook.format) {
                    let button = Button {
                        NativeHaptic.impact("read")
                        do { reader = ReadingSource(account: entry.account, itemID: entry.media.libraryItemID, title: entry.media.title, ebook: ebook, file: try downloads.ebookURL(entry), progress: entry.readingProgress, fileID: entry.supplementaryID, progressGeneration: entry.media.progressGeneration) }
                        catch { self.error = error.localizedDescription }
                    } label: {
                        Label { Text(entry.tracks.isEmpty ? l10n("Read") : l10n("Read {0}", ebook.format.uppercased())).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "book.fill") }
                            .font(.body.weight(.semibold)).padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 44)
                    }.accessibilityIdentifier("read-downloaded-ebook")
                    if entry.tracks.isEmpty { button.foregroundColor(.white).nativeGlassButton(prominent: true).modifier(ShelfPrimaryTint()) }
                    else { button.nativeGlassButton() }
                }
                // The largest text sizes would otherwise push the actions below the screen.
                if sizeCategory.isAccessibilityCategory { savedLabel }
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundColor(.red) }
            }.listRowBackground(Color.clear).modifier(HiddenRowSeparators())
            if !entry.chapters.isEmpty {
                Section(header: Text(l10n("Chapters")).foregroundColor(ShelfStyle.secondaryText)) {
                    ForEach(entry.chapters) { chapter in ChapterRow(title: chapter.title, duration: chapter.end - chapter.start) }
                }
            }
            Section {
                Button { NativeHaptic.impact("delete-local"); Task { await downloads.remove(entry, player: player); presentation.wrappedValue.dismiss() } } label: { DownloadActionText(l10n("Remove download")) }
                    .foregroundColor(.red).buttonStyle(BorderlessButtonStyle())
            }
        }.givesTabsRoom().navigationTitle(entry.media.title).navigationBarTitleDisplayMode(.inline)
            .fullScreenCover(item: $reader) { source in EbookReader(source: source, api: downloads.api, store: readingStore) }
    }
    private var savedLabel: some View { SavedLabel(size: downloads.size(of: entry), font: .callout) }
}

/// Native List navigation rows can impose a single-line label on sibling actions.
/// Keep each essential action independently tappable and let its text grow.
private struct DownloadActionText: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title)
            .lineLimit(nil)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }
}
