import SwiftUI
import WebKit
import UIKit
import Combine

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

    /// Settles which saved place is the latest, then reads the file, unless the account changes meanwhile.
    @MainActor func load(api: APIClient, store: ReadingStore) async throws -> (data: Data, saved: ReadingStore.Position?) {
        if fileID == nil {
            if let progress { try store.adopt(progress, account: account, itemID: itemID, format: ebook.format) }
            if file == nil { await store.reconcile(api: api, account: account, itemID: itemID, format: ebook.format) }
        }
        guard try await api.currentAccount() == account else { throw CancellationError() }
        let data: Data
        if let file { data = try await Task.detached { try Data(contentsOf: file, options: .mappedIfSafe) }.value }
        else { data = try await api.ebookData(itemID: itemID, ebook: ebook) }
        try Task.checkCancellation()
        guard try await api.currentAccount() == account else { throw CancellationError() }
        // Only the web view has to hold a whole book in memory.
        guard !data.isEmpty, ebook.format == "pdf" || data.count <= 256 * 1024 * 1024 else { throw Failure.invalid }
        return (data, store.position(account: account, itemID: itemID, format: ebook.format, fileID: fileID))
    }
    @MainActor func save(_ location: String, fraction: Double, rotation: Int = 0, api: APIClient, store: ReadingStore) throws {
        try store.update(account: account, itemID: itemID, format: ebook.format, location: location, fraction: fraction, rotation: rotation, fileID: fileID, progressGeneration: progressGeneration)
        store.sync(api: api)
    }
    enum Failure: LocalizedError {
        case invalid
        var errorDescription: String? { NativeStrings.current("This document is empty or too large to open.") }
    }
}

/// Serves the reader page and the open book from the app itself. Nothing else is reachable.
@MainActor final class ReaderFiles: NSObject, WKURLSchemeHandler {
    static let scheme = "bookshelf-reader"
    static let page = URL(string: scheme + "://reader/reader.html")!
    var book: Data?
    private var active: Set<ObjectIdentifier> = []
    private var pin: NSKeyValueObservation?
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let (data, type) = content(url) else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
        let id = ObjectIdentifier(task)
        active.insert(id)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type, "Content-Length": String(data.count), "Cache-Control": "no-store"])!
        task.didReceive(response)
        Task {
            for start in stride(from: 0, to: data.count, by: 4 << 20) {
                guard active.contains(id) else { return }
                task.didReceive(data.subdata(in: start..<min(start + 4 << 20, data.count)))
                await Task.yield()
            }
            if active.remove(id) != nil { task.didFinish() }
        }
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { active.remove(ObjectIdentifier(task)) }
    private func content(_ url: URL) -> (Data, String)? {
        switch url.path {
        case "/book": return book.map { ($0, "application/octet-stream") }
        case "/reader.html": return asset("reader", "html").map { ($0, "text/html; charset=utf-8") }
        case "/engine.min.js": return asset("engine.min", "js").map { ($0, "text/javascript; charset=utf-8") }
        default: return nil
        }
    }
    private func asset(_ name: String, _ type: String) -> Data? {
        Bundle.main.url(forResource: name, withExtension: type, subdirectory: "ReaderAssets").flatMap { try? Data(contentsOf: $0) }
    }
    func makeWebView(_ handler: WKScriptMessageHandler) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // An iPad ignores the reader's font size in its desktop mode.
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
        configuration.userContentController.add(handler, name: "reader")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.isOpaque = false; web.backgroundColor = .clear; web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false; web.scrollView.contentInsetAdjustmentBehavior = .never
        // A keyboard over a sheet scrolls the page behind it, which would leave the text out of view.
        pin = web.scrollView.observe(\.contentOffset) { scroll, _ in
            if scroll.contentOffset != .zero, scroll.zoomScale <= scroll.minimumZoomScale { scroll.contentOffset = .zero }
        }
        #if DEBUG && ABS_SDK_18
        if #available(iOS 16.4, *) { web.isInspectable = true }
        #endif
        return web
    }
}

/// Keeps the screen awake and turns pages with the volume buttons while a reader is in front.
@MainActor final class ReaderHardware {
    private let volume = ReaderVolume()
    private var previousIdleTimer: Bool?
    private var attached = false
    private var listening = false
    private var active = true
    private var preferences: ReaderPreferences { ReaderPreferenceStore.shared.value }
    private var changes: AnyCancellable?
    func attach(to view: UIView, turn: @escaping (Bool) -> Void) {
        guard !attached else { return }
        attached = true
        previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
        volume.attach(to: view) { [weak self] up in turn(self?.preferences.volume == "mirrored" ? up : !up) }
        changes = ReaderPreferenceStore.shared.$value.sink { [weak self] in self?.apply($0) }
    }
    func context(listening: Bool, active: Bool) { self.listening = listening; self.active = active; apply(preferences) }
    private func apply(_ preferences: ReaderPreferences) {
        guard attached else { return }
        if let previousIdleTimer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimer || preferences.keepAwake }
        volume.enabled(active && preferences.volume != "none" && (preferences.volumeWhileListening || !listening))
    }
    func detach() {
        guard attached else { return }
        attached = false; changes = nil
        if let previousIdleTimer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimer }
        volume.detach()
    }
}

private struct ReaderContext: ViewModifier {
    @EnvironmentObject private var player: ApplePlayback
    @Environment(\.scenePhase) private var scenePhase
    let hardware: ReaderHardware
    let covered: Bool
    func body(content: Content) -> some View {
        let listening = player.session != nil || player.preparing, active = scenePhase == .active && !covered
        content.onAppear { hardware.context(listening: listening, active: active) }
            .onChange(of: listening) { hardware.context(listening: $0, active: active) }
            .onChange(of: active) { hardware.context(listening: listening, active: $0) }
    }
}
extension View {
    func readerHardware(_ hardware: ReaderHardware, covered: Bool) -> some View { modifier(ReaderContext(hardware: hardware, covered: covered)) }
}

private final class WeakMessages: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { target?.userContentController(controller, didReceive: message) }
}

@MainActor private final class BookReading: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    struct Note: Identifiable { let id = UUID(); let text: String; let href: String }
    @Published private(set) var chapters: [ReaderChapter] = []
    @Published private(set) var chapter: Int?
    @Published private(set) var place = ReaderPlace()
    @Published private(set) var ready = false
    @Published private(set) var error: String?
    @Published private(set) var savingError: String?
    @Published private(set) var locationWarning: String?
    @Published private(set) var results: [ReaderMatch] = []
    @Published private(set) var searching = false
    @Published private(set) var searched = ""
    @Published var note: Note?
    @Published var controls = true
    let source: ReadingSource
    let hardware = ReaderHardware()
    private let api: APIClient
    private let store: ReadingStore
    private let files = ReaderFiles()
    private(set) lazy var web: WKWebView = {
        let web = files.makeWebView(WeakMessages(self))
        web.accessibilityIdentifier = source.ebook.format + "-document"
        web.navigationDelegate = self
        return web
    }()
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var shell = false
    private var restarts = 0
    private var searchID = 0
    private var style: Style?
    private var pending: Opening?
    private struct Opening: Encodable { let format: String; let location: String?; let style: Style }
    struct Style: Encodable, Equatable {
        let foreground: String, link: String, highlight: String, override: Bool, font: String
        let scale: Double, spacing: Double, stroke: Double, gap: Double
        let justified: Bool, spread: String, animated: Bool
        init(_ preferences: ReaderPreferences, palette: ReaderPalette, animated: Bool) {
            foreground = ReaderPalette.css(palette.text); link = ReaderPalette.css(palette.accent); override = palette.overrides
            highlight = palette.dark ? "#b98a2f" : "#ffd84d"
            font = preferences.readerFont.css; scale = preferences.scale; spacing = preferences.spacing; stroke = preferences.stroke
            gap = preferences.margins == "narrow" ? 4.5 : preferences.margins == "wide" ? 13 : 8
            justified = preferences.justified; spread = preferences.spread; self.animated = animated
        }
    }
    init(source: ReadingSource, api: APIClient, store: ReadingStore) { self.source = source; self.api = api; self.store = store }

    func open(_ style: Style) {
        self.style = style
        guard task == nil, !ready else { return }
        hardware.attach(to: web) { [weak self] forward in if self?.ready == true { self?.turn(forward) } }
        let id = UUID(); generation = id
        error = nil
        if !shell { web.load(URLRequest(url: ReaderFiles.page)) }
        task = Task {
            defer { if generation == id { task = nil } }
            do {
                let (data, saved) = try await source.load(api: api, store: store)
                guard generation == id, let style = self.style else { throw CancellationError() }
                files.book = data
                pending = Opening(format: source.ebook.format, location: saved.flatMap { $0.location.isEmpty ? nil : $0.location }, style: style)
                openPending()
            } catch { if !(error is CancellationError), generation == id { self.error = error.localizedDescription } }
        }
    }
    private func openPending() {
        guard shell, let pending else { return }
        self.pending = nil
        call("openBook", pending)
    }
    func restyle(_ style: Style) {
        guard style != self.style else { return }
        self.style = style
        if ready { call("setStyle", style) }
    }
    func close() {
        hardware.detach()
        generation = UUID(); task?.cancel(); task = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        web.stopLoading(); web.navigationDelegate = nil; files.book = nil
    }

    func turn(_ forward: Bool) { call("turn", forward) }
    func seek(_ fraction: Double) { call("goToFraction", fraction) }
    func goBack() { call("goBack", 0) }
    func go(to chapter: ReaderChapter) { call("goToChapter", chapter.id) }
    func follow(_ note: Note) { self.note = nil; call("openNote", note.href) }
    private var places: [Int: String] = [:]
    func go(to match: ReaderMatch) { if let place = places[match.id] { call("goToResult", place) } }
    func search(_ text: String) {
        searchID += 1; results = []; places = [:]; searched = text
        searching = !text.isEmpty
        call("search", searchID, text)
    }
    /// The chapter a spot in the book falls in, for the scrubber.
    func describe(_ fraction: Double) -> String {
        let percent = ReaderText.percent(fraction)
        guard let start = chapters.last(where: { ($0.start ?? 2) <= fraction + 1e-6 })?.start else { return percent }
        // Chapters inside one file are only known to start where the file does, so which of them this is cannot be told.
        let same = chapters.filter { $0.start == start }
        guard let chapter = same.first, !same.dropFirst().contains(where: { $0.level <= chapter.level }) else { return percent }
        return chapter.title + " · " + percent
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let value = message.body as? [String: Any] else { return }
        if value["shell"] != nil { shell = true; openPending() }
        if let items = value["contents"] as? [[String: Any]] {
            chapters = items.compactMap { item in
                guard let id = item["id"] as? Int, let title = item["title"] as? String, !title.isEmpty else { return nil }
                let start = item["start"] as? Double ?? -1
                return ReaderChapter(id: id, title: title, level: item["level"] as? Int ?? 0, start: start < 0 ? nil : start)
            }
            place.rightToLeft = value["rightToLeft"] as? Bool ?? false
        }
        if let warned = value["warning"] as? Bool {
            locationWarning = warned ? NativeStrings.current("The saved location is not understood by this reader. It is kept until you choose a new passage.") : nil
        }
        if let moved = value["place"] as? [String: Any] { arrived(moved) }
        if value["ready"] != nil { ready = true; error = nil; restarts = 0; if let style { call("setStyle", style) } }
        if let tapped = value["tapped"] as? String { controls = tapped == "middle" ? !controls : false }
        if let found = value["note"] as? [String: String], let text = found["text"], let href = found["href"] { note = Note(text: text, href: href) }
        if let link = (value["link"] as? String).flatMap(URL.init), ["http", "https", "mailto"].contains(link.scheme?.lowercased() ?? "") { UIApplication.shared.open(link) }
        if let found = value["results"] as? [[String: String]], value["search"] as? Int == searchID {
            for item in found {
                guard let place = item["place"], let match = item["match"] else { continue }
                places[results.count] = place
                results.append(ReaderMatch(id: results.count, heading: item["chapter"] ?? "", before: item["before"] ?? "", match: match, after: item["after"] ?? ""))
            }
        }
        if value["searched"] as? Int == searchID { searching = false }
        if value["stopped"] != nil { ready = false; error = NativeStrings.current("The reader stopped. Close and reopen the book to restore your passage.") }
        if let failure = value["error"] as? String, !ready { error = NativeStrings.current("This {0} could not be opened: {1}", source.ebook.format.uppercased(), failure) }
    }
    private func arrived(_ moved: [String: Any]) {
        guard let fraction = moved["fraction"] as? Double, fraction.isFinite, (0...1).contains(fraction) else { return }
        let left = moved["left"] as? Int ?? -1, back = moved["back"] as? Double ?? -1
        chapter = (moved["chapterID"] as? Int).flatMap { $0 < 0 ? nil : $0 }
        var next = place
        next.fraction = fraction; next.chapter = moved["chapter"] as? String ?? ""; next.position = ReaderText.percent(fraction)
        next.footnote = left < 0 ? "" : left == 0 ? NativeStrings.current("Last page in chapter") : left == 1 ? NativeStrings.current("1 page left in chapter") : NativeStrings.current("{0} pages left in chapter", left)
        next.atStart = moved["atStart"] as? Bool ?? false; next.atEnd = moved["atEnd"] as? Bool ?? false
        next.back = back < 0 ? nil : ReaderText.percent(back)
        place = next
        if moved["touched"] as? Bool == true { controls = false }
        guard let location = moved["location"] as? String, validLocation(location) else { return }
        do { try source.save(location, fraction: fraction, api: api, store: store); savingError = nil }
        catch { savingError = NativeStrings.current("Reading could not be saved: {0}", error.localizedDescription) }
    }
    private func validLocation(_ location: String) -> Bool {
        source.ebook.format == "epub" ? location.hasPrefix("epubcfi(") : location.range(of: "^mobi:1:[0-9]+:[0-9]+$", options: .regularExpression) != nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler([ReaderFiles.scheme, "blob", "about"].contains(action.request.url?.scheme ?? "") ? .allow : .cancel)
    }
    /// The system can reclaim the page's memory; the book then opens again at the last saved place.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false; shell = false; restarts += 1
        if restarts <= 2, let style { task?.cancel(); task = nil; open(style) }
        else { error = NativeStrings.current("The reader stopped. Close and reopen the book to restore your passage.") }
    }
    private func call(_ name: String, _ arguments: Encodable...) {
        let encoded = arguments.compactMap { argument in (try? JSONEncoder().encode(Argument(value: argument))).flatMap { String(data: $0, encoding: .utf8) } }
        guard encoded.count == arguments.count else { return }
        web.evaluateJavaScript("reader." + name + "(" + encoded.joined(separator: ",") + "); null;")
    }
    private struct Argument: Encodable { let value: Encodable; func encode(to encoder: Encoder) throws { try value.encode(to: encoder) } }
}

private struct BookCanvas: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ web: WKWebView, context: Context) {}
}

struct BookReader: View {
    private enum Panel: String, Identifiable { case contents, search, settings; var id: String { rawValue } }
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var reading: BookReading
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @State private var panel: Panel?
    @State private var query = ""
    private let store: ReadingStore
    init(source: ReadingSource, api: APIClient, store: ReadingStore) {
        self.store = store
        _reading = StateObject(wrappedValue: BookReading(source: source, api: api, store: store))
    }
    private var palette: ReaderPalette { preferences.value.readerTheme.palette(appearance) }
    private var style: BookReading.Style { .init(preferences.value, palette: palette, animated: !reduceMotion) }
    var body: some View {
        ReaderStage(
            store: store, title: reading.source.title, palette: palette, controls: $reading.controls, ready: reading.ready,
            opening: l10n("Opening {0}…", reading.source.ebook.format.uppercased()), error: reading.error, retry: { reading.open(style) },
            place: reading.place, warning: reading.locationWarning, savingError: reading.savingError,
            turn: reading.turn, seek: reading.seek, preview: reading.describe, goBack: reading.goBack
        ) {
            HStack(spacing: 0) {
                Button { panel = .search } label: { ReaderSymbol("magnifyingglass") }.accessibilityLabel(l10n("Search"))
                Button { panel = .contents } label: { ReaderSymbol("list.bullet") }.accessibilityLabel(l10n("Contents"))
                Button { panel = .settings } label: { ReaderSymbol("textformat.size") }.accessibilityLabel(l10n("Reading settings"))
            }
        } canvas: { BookCanvas(web: reading.web) }
            .sheet(item: $panel) { panel in
                switch panel {
                case .contents: ReaderContentsSheet(chapters: reading.chapters, current: reading.chapter) { reading.go(to: $0) }
                case .search: ReaderSearchSheet(query: $query, results: reading.results, searching: reading.searching, searched: reading.searched, search: reading.search) { reading.go(to: $0) }
                case .settings: ReaderSettingsSheet(title: l10n("Reading settings"), content: .text) { EmptyView() }
                }
            }
            .background(EmptyView().sheet(item: $reading.note) { note in NoteSheet(note: note.text) { reading.follow(note) } })
            .readerHardware(reading.hardware, covered: panel != nil || reading.note != nil)
            .onAppear { reading.open(style) }
            .onChange(of: style) { reading.restyle($0) }
            .onDisappear { reading.close() }
    }
}

private struct NoteSheet: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    let note: String
    let follow: () -> Void
    var body: some View {
        NativeNavigation {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(note).font(.system(.body, design: .serif)).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading)
                    Button(l10n("Go to note"), action: follow).frame(minHeight: 44)
                }.padding(20)
            }.navigationTitle(l10n("Note")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { presentation.wrappedValue.dismiss() } } }
        }.statusBar(hidden: true).readerSettingsSheet().readerSheetColors()
    }
}

struct EbookReader: View {
    let source: ReadingSource
    let api: APIClient
    let store: ReadingStore
    var body: some View {
        Group {
            switch source.ebook.format {
            case "pdf": PDFReader(source: source, api: api, store: store)
            case "cbz", "cbr": ComicReader(source: source, api: api, store: store)
            default: BookReader(source: source, api: api, store: store)
            }
        }.nativeLocalization()
    }
}
