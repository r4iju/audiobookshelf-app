import SwiftUI
import PDFKit

@MainActor private final class RestoringPDFView: PDFView {
    var restorePage: PDFPage?
    var restored: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0, let page = restorePage else { return }
        restorePage = nil
        go(to: page)
        accessibilityValue = page.string
        restored?()
    }
}

struct ReadingSource: Identifiable {
    let id = UUID()
    let account: AccountIdentity
    let itemID: String
    let title: String
    let ebook: EbookFile
    let file: URL?
    var progress: MediaProgress? = nil
    var fileID: String? = nil
    var progressGeneration: Int? = nil
}

@MainActor private final class PDFReading: ObservableObject {
    @Published private(set) var document: PDFDocument?
    @Published private(set) var page = 1
    @Published private(set) var count = 0
    @Published private(set) var rotation = 0
    @Published private(set) var error: String?
    @Published private(set) var locationWarning: String?
    private var unknownLocation = false
    @Published var continuous = UserDefaults.standard.bool(forKey: "previewPDFContinuous") {
        didSet { UserDefaults.standard.set(continuous, forKey: "previewPDFContinuous"); configureDisplay() }
    }
    weak var view: PDFView?
    let source: ReadingSource
    let api: APIClient
    let store: ReadingStore
    private var observer: NSObjectProtocol?
    private var originalRotations: [Int] = []
    var displayedRotation: Int { document?.page(at: page - 1)?.rotation ?? rotation }
    private var restoring = false
    private var opening: Task<Void, Never>?
    private var openingID = UUID()
    init(source: ReadingSource, api: APIClient, store: ReadingStore) { self.source = source; self.api = api; self.store = store }
    func open() {
        guard document == nil, opening == nil else { return }
        let id = UUID(); openingID = id; error = nil
        opening = Task {
            await load(id: id)
            if openingID == id { opening = nil }
        }
    }
    func cancelOpen() { openingID = UUID(); opening?.cancel(); opening = nil }
    private func load(id: UUID) async {
        do {
            if source.fileID == nil {
                if let progress = source.progress { try store.adopt(progress, account: source.account, itemID: source.itemID, format: "pdf") }
                if source.file == nil { await store.reconcile(api: api, account: source.account, itemID: source.itemID, format: "pdf") }
            }
            try Task.checkCancellation()
            guard try await api.currentAccount() == source.account else { throw APIError.signInRequired }
            let data: Data
            if let file = source.file { data = try await Task.detached { try Data(contentsOf: file, options: .mappedIfSafe) }.value }
            else { data = try await api.ebookData(itemID: source.itemID, ebook: source.ebook) }
            guard !Task.isCancelled, openingID == id, try await api.currentAccount() == source.account else { throw CancellationError() }
            guard let document = PDFDocument(data: data), document.pageCount > 0, !document.isLocked else { throw ReaderFailure.invalidPDF }
            count = document.pageCount
            let saved = store.position(account: source.account, itemID: source.itemID, format: "pdf", fileID: source.fileID)
            let location = saved?.location ?? ""
            let restoredPage = Int(location)
            unknownLocation = !location.isEmpty && !(restoredPage.map { (1...count).contains($0) } ?? false)
            locationWarning = unknownLocation ? NativeStrings.current("The saved location is not understood by this reader. It is kept until you choose a new passage.") : nil
            page = unknownLocation ? 1 : restoredPage ?? 1
            rotation = saved?.rotation ?? 0
            originalRotations = (0..<count).map { document.page(at: $0)?.rotation ?? 0 }
            for index in 0..<count { document.page(at: index)?.rotation = (originalRotations[index] + rotation) % 360 }
            guard openingID == id else { return }
            self.document = document
            error = nil
        } catch { if openingID == id, !(error is CancellationError) { self.error = error.localizedDescription } }
    }
    func attach(_ view: PDFView) {
        self.view = view
        restoring = true
        view.document = document
        view.displayMode = continuous ? .singlePageContinuous : .singlePage
        view.displayDirection = .horizontal
        view.autoScales = true
        if let target = document?.page(at: page - 1) { view.go(to: target); view.accessibilityValue = target.string }
        configureDisplay()
        observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.changedPage() }
        }
    }
    private func configureDisplay() {
        guard let view = view as? RestoringPDFView else { return }
        restoring = true
        view.restorePage = document?.page(at: page - 1)
        view.restored = { [weak self] in self?.restoring = false }
        view.displayMode = continuous ? .singlePageContinuous : .singlePage
        view.setNeedsLayout()
    }
    func detach() { if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil; view = nil }
    func move(_ amount: Int) {
        go(to: min(max(page + amount, 1), count))
    }
    func go(to number: Int) {
        guard number >= 1, number <= count, let target = document?.page(at: number - 1) else { return }
        unknownLocation = false
        view?.go(to: target); changedPage()
    }
    func rotate() {
        rotation = (rotation + 90) % 360
        for index in 0..<count { document?.page(at: index)?.rotation = (originalRotations[index] + rotation) % 360 }
        view?.layoutDocumentView(); view?.autoScales = true
        save()
    }
    private func changedPage() {
        guard !restoring, let document, let current = view?.currentPage else { return }
        let next = document.index(for: current) + 1
        if unknownLocation && next == page { return }
        unknownLocation = false
        page = next
        view?.accessibilityValue = current.string
        save()
    }
    private func save() {
        guard !unknownLocation else { return }
        locationWarning = nil
        do {
            try store.update(account: source.account, itemID: source.itemID, format: "pdf", location: String(page), fraction: Double(page - 1) / Double(max(count, 1)), rotation: rotation, fileID: source.fileID, progressGeneration: source.progressGeneration)
            store.sync(api: api)
        } catch { self.error = NativeStrings.current("Reading could not be saved on this device: {0}", error.localizedDescription) }
    }
    enum ReaderFailure: LocalizedError {
        case invalidPDF
        var errorDescription: String? { NativeStrings.current("This PDF could not be opened. It may be damaged or require a password. Check the original file and retry.") }
    }
}

private struct NativePDFCanvas: UIViewRepresentable {
    @ObservedObject var reading: PDFReading
    func makeUIView(context: Context) -> PDFView {
        let view = RestoringPDFView(); view.backgroundColor = .secondarySystemBackground
        view.accessibilityIdentifier = "pdf-document"; view.accessibilityLabel = "PDF document"
        reading.attach(view)
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {}
    static func dismantleUIView(_ view: PDFView, coordinator: ()) {}
}

struct PDFReader: View {
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var player: ApplePlayback
    @StateObject private var reading: PDFReading
    @State private var requestedPage = ""
    @State private var settings = false
    @ObservedObject private var store: ReadingStore
    @Environment(\.presentationMode) private var presentation
    @Environment(\.nativeStrings) private var l10n
    init(source: ReadingSource, api: APIClient, store: ReadingStore) {
        self.store = store
        _reading = StateObject(wrappedValue: PDFReading(source: source, api: api, store: store))
    }
    var body: some View {
        NativeNavigation {
            VStack(spacing: 0) {
                if reading.document != nil {
                    NativePDFCanvas(reading: reading)
                    if player.session != nil { ReaderAudioControls() }
                    if let warning = reading.locationWarning { Text(warning).font(.caption).padding(.horizontal).padding(.top, 8).accessibilityIdentifier("reading-location-warning") }
                    if let error = reading.error ?? store.error ?? player.error {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(.red).padding()
                    } else if store.waitingForListening {
                        Text(l10n("Page saved on this device. Sync follows when listening closes.")).font(.caption).foregroundColor(ShelfStyle.secondaryText).padding()
                    }
                } else if let error = reading.error { RecoveryCard(message: error) { reading.open() }.padding() }
                else { ProgressView(l10n("Opening PDF…")).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }.background(appearance.background).navigationTitle(reading.source.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) { Button(l10n("Close reader")) { presentation.wrappedValue.dismiss() } }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { settings = true } label: { Image(systemName: "slider.horizontal.3") }
                            .accessibilityLabel(l10n("Page actions")).disabled(reading.document == nil)
                    }
                    ToolbarItem(placement: .bottomBar) {
                        Button { reading.move(-1) } label: { Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44) }
                            .accessibilityLabel(l10n("Previous page")).disabled(reading.page <= 1)
                    }
                    ToolbarItem(placement: .bottomBar) {
                        if reading.count > 0 { Text(l10n("Page {0} of {1}", reading.page, reading.count)).font(.callout.monospacedDigit()) }
                    }
                    ToolbarItem(placement: .bottomBar) {
                        Button { reading.move(1) } label: { Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44) }
                            .accessibilityLabel(l10n("Next page")).disabled(reading.page >= reading.count)
                    }
                }
                .sheet(isPresented: $settings) {
                    NativeNavigation {
                        ShelfForm {
                            Section(header: Text(l10n("Go to page"))) {
                                TextField(l10n("Page"), text: $requestedPage).keyboardType(.numberPad).accessibilityIdentifier("reader-page")
                                Button(l10n("Go to page")) {
                                    if let page = Int(requestedPage) { reading.go(to: page) }
                                    requestedPage = ""
                                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                    settings = false
                                }.disabled(Int(requestedPage).map { $0 < 1 || $0 > reading.count } ?? true)
                            }
                            Section(header: Text(l10n("Display"))) {
                                Button(l10n("Rotate page")) { reading.rotate() }
                                Text(l10n("Rotation {0}°", reading.displayedRotation)).font(.callout.monospacedDigit()).foregroundColor(ShelfStyle.secondaryText)
                                Toggle(l10n("Continuous"), isOn: $reading.continuous).accessibilityLabel(l10n("Continuous"))
                            }
                        }.navigationTitle(l10n("Page actions")).navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { settings = false } } }
                    }.listeningSheet()
                }
        }
            .onAppear { reading.open() }
            .onDisappear { reading.cancelOpen(); reading.detach() }
    }
}

struct ReaderAudioControls: View {
    @EnvironmentObject private var player: ApplePlayback
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.sizeCategory) private var sizeCategory
    var body: some View {
        Group {
            if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 8) { context; transport }
            } else {
                HStack(spacing: 16) { context; Spacer(minLength: 8); transport }
            }
        }.padding(.horizontal).padding(.vertical, 8).background(Color(UIColor.secondarySystemBackground))
    }
    private var context: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(player.title).font(.caption).lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
            HStack(spacing: 4) {
                PlaybackTime(player) { Text(String(Int(player.currentTime))).font(.caption.monospacedDigit()).accessibilityIdentifier("reader-audio-elapsed") }
                Text(l10n("sec")).font(.caption).foregroundColor(ShelfStyle.secondaryText)
            }
        }
    }
    private var transport: some View {
        HStack(spacing: 16) {
            playbackToggle(player, prefix: "reader-").frame(minWidth: 44, minHeight: 44)
            Button {
                Task { do { try await player.stop() } catch { player.error = ConnectionStore.recovery(for: error) } }
            } label: { Image(systemName: "stop.fill").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel(l10n("Stop listening"))
        }.buttonStyle(BorderlessButtonStyle())
    }
}
