import SwiftUI
import WebKit
import UIKit
import Combine
import CryptoKit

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
    /// A page stays where it is put, unless the whole chapter scrolls.
    var pinned = true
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
    func makeWebView(_ handler: WKScriptMessageHandler) -> ReaderWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // An iPad ignores the reader's font size in its desktop mode.
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
        configuration.userContentController.add(handler, name: "reader")
        let web = ReaderWebView(frame: .zero, configuration: configuration)
        web.isOpaque = false; web.backgroundColor = .clear; web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false; web.scrollView.contentInsetAdjustmentBehavior = .never
        // A keyboard over a sheet scrolls the page behind it, which would leave the text out of view.
        pin = web.scrollView.observe(\.contentOffset) { [weak self] scroll, _ in
            if self?.pinned == true, scroll.contentOffset != .zero, scroll.zoomScale <= scroll.minimumZoomScale { scroll.contentOffset = .zero }
        }
        #if DEBUG && ABS_SDK_18
        if #available(iOS 16.4, *) { web.isInspectable = true }
        #endif
        return web
    }
}

final class ReaderWebView: WKWebView {
    /// Turns the selected text into a highlight, and opens its note when asked to.
    var highlight: ((Bool) -> Void)?
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        if #available(iOS 16, *), hasText { builder.addHighlighting(highlight) }
    }
    /// A picture can be held too, but there is nothing in it to copy or highlight.
    private var hasText: Bool { super.canPerformAction(#selector(copy(_:)), withSender: nil) }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        LegacySelectionMenu.owns(action) ? highlight != nil && hasText : super.canPerformAction(action, withSender: sender)
    }
    @objc func highlightSelection(_ sender: Any?) { highlight?(false) }
    @objc func noteSelection(_ sender: Any?) { highlight?(true) }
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

/// A web view with the reader's own page in it. Starting one takes longer than opening most books, so the screen that
/// offers a book keeps one ready.
@MainActor final class ReaderShell: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private static var spare: ReaderShell?
    static func prepare() { if spare == nil { spare = ReaderShell(); spare?.load() } }
    static func discard() { spare = nil }
    fileprivate static func take() -> ReaderShell { defer { spare = nil }; return spare ?? ReaderShell() }

    fileprivate let files = ReaderFiles()
    fileprivate private(set) lazy var web: ReaderWebView = {
        let web = files.makeWebView(WeakMessages(self))
        web.navigationDelegate = self
        return web
    }()
    fileprivate weak var reader: WKScriptMessageHandler?
    fileprivate private(set) var loaded = false
    private var loading = false
    fileprivate func load() {
        guard !loading else { return }
        loading = true
        web.load(URLRequest(url: ReaderFiles.page))
    }
    fileprivate func stopped() { loading = false; loaded = false }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.frameInfo.isMainFrame, (message.body as? [String: Any])?["shell"] != nil { loaded = true }
        reader?.userContentController(controller, didReceive: message)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { stopped() }
}

@MainActor private final class BookReading: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    struct Note: Identifiable { let id = UUID(); let text: String; let href: String }
    struct Picture: Identifiable { let id = UUID(); let image: UIImage; let caption: String }
    @Published private(set) var chapters: [ReaderChapter] = []
    private var starts: [Int: Int] = [:]
    @Published private(set) var chapter: Int?
    @Published private(set) var place = ReaderPlace()
    @Published private(set) var ready = false
    @Published private(set) var error: String?
    @Published private(set) var savingError: String?
    @Published private(set) var locationWarning: String?
    @Published private(set) var results: [ReaderMatch] = []
    @Published private(set) var searching = false
    @Published private(set) var searched = ""
    /// Whether the book can run down the screen instead of turning; upright and fixed pages cannot.
    @Published private(set) var scrolls = true
    /// Whether every page is a finished drawing, which has no lines to lay a highlight behind.
    @Published private(set) var drawings = false
    @Published private(set) var paired = false
    @Published var note: Note?
    @Published var picture: Picture?
    @Published var controls = true { didSet { if ready, controls != oldValue { call("setControls", controls) } } }
    /// The bookmarks on the page that is open.
    @Published private(set) var bookmarks: [String] = []
    let source: ReadingSource
    let marks: ReaderMarks
    let hardware = ReaderHardware()
    private let api: APIClient
    private let store: ReadingStore
    private let shell = ReaderShell.take()
    private var files: ReaderFiles { shell.files }
    private(set) lazy var web: ReaderWebView = {
        let web = shell.web
        shell.reader = self
        web.accessibilityIdentifier = source.ebook.format + "-document"
        web.navigationDelegate = self
        return web
    }()
    private(set) lazy var turner = PageTurner(web: web, book: .init(
        ends: { [weak self] in guard let place = self?.place else { return false }; return $0 ? place.atEnd : place.atStart },
        peek: { [weak self] in await self?.ask("return await reader.peek(forward)", ["forward": $0]) as? Bool ?? false },
        settle: { [weak self] in _ = await self?.ask("await reader.settle(turned)", ["turned": $0]) },
        handled: { [weak self] in self?.controls = false }))
    private var task: Task<Void, Never>?
    /// From asking for the book until the page has it on show or gives up.
    private var opening = false
    private var generation = UUID()
    private var restarts = 0
    private var searchID = 0
    private var style: Style?
    private var pending: Opening?
    private struct Opening: Encodable { let format: String; let location: String?; let style: Style; let counted: [PageCounts.Count]; let marks: [Mark] }
    private struct Mark: Encodable, Hashable { let id: String, kind: String, place: String, color: String, note: Bool }
    private var drawn: Set<Mark> = []
    private var changes: Set<AnyCancellable> = []
    struct Style: Encodable, Equatable {
        struct Insets: Encodable, Equatable {
            let top: Double, bottom: Double, left: Double, right: Double
            init(_ edges: EdgeInsets, flipped: Bool) {
                top = edges.top; bottom = edges.bottom
                left = flipped ? edges.trailing : edges.leading; right = flipped ? edges.leading : edges.trailing
            }
        }
        let page: String, foreground: String, secondary: String, link: String, dark: Bool, override: Bool, font: String
        let scale: Double, spacing: Double, stroke: Double, letters: Double, words: Double, margin: Double
        let justified: Bool, spread: String, flow: String, locale: String, insets: Insets, ribbon: Insets, marks: [String: Highlight]
        struct Highlight: Encodable, Equatable { let fill: String, ink: String }
        init(_ preferences: ReaderPreferences, palette: ReaderPalette, frame: StageFrame, language: NativeLanguage) {
            page = ReaderPalette.css(palette.page); foreground = ReaderPalette.css(palette.text); secondary = ReaderPalette.css(palette.secondary)
            link = ReaderPalette.css(palette.accent); dark = palette.dark; override = palette.overrides
            var colors = Dictionary(uniqueKeysWithValues: HighlightColor.allCases.map { ($0.rawValue, Highlight(fill: ReaderPalette.css(palette.washed($0.fill(dark: palette.dark))), ink: ReaderPalette.css($0.ink(dark: palette.dark)))) })
            colors["found"] = Highlight(fill: ReaderPalette.css(palette.washed(palette.dark ? 0x8a4700 : 0xffb95c)), ink: palette.dark ? "#ffa94d" : "#d97700")
            marks = colors
            font = preferences.readerFont.css; scale = preferences.scale; spacing = preferences.spacing; stroke = preferences.stroke
            letters = preferences.letters; words = preferences.words
            margin = preferences.margins == "narrow" ? 5 : preferences.margins == "wide" ? 12 : 8
            justified = preferences.justified; spread = preferences.spread; flow = preferences.pageMotion == .scroll ? "scroll" : "paged"
            locale = language.locale.identifier
            insets = .init(frame.text, flipped: language.isRightToLeft); ribbon = .init(frame.ribbon, flipped: language.isRightToLeft)
        }
    }
    init(source: ReadingSource, api: APIClient, store: ReadingStore, annotations: AnnotationStore) {
        self.source = source; self.api = api; self.store = store
        marks = ReaderMarks(source: source, api: api, store: annotations)
        super.init()
        marks.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &changes)
        marks.$all.sink { [weak self] in self?.draw($0) }.store(in: &changes)
    }

    func open(_ style: Style) {
        self.style = style
        guard !opening, !ready else { return }
        opening = true
        hardware.attach(to: web) { [weak self] forward in if self?.ready == true { self?.controls = false; self?.turn(forward) } }
        let id = UUID(); generation = id
        error = nil
        marks.open()
        shell.load()
        task = Task {
            defer { if generation == id { task = nil } }
            do {
                let (data, saved) = try await source.load(api: api, store: store)
                guard generation == id, let style = self.style else { throw CancellationError() }
                files.book = data
                counts = PageCounts(book: source.itemID + "/" + source.ebook.ino + "/" + String(data.count))
                pending = Opening(format: source.ebook.format, location: saved.flatMap { $0.location.isEmpty ? nil : $0.location }, style: style, counted: counts?.known ?? [], marks: listed(marks.all))
                openPending()
            } catch { if generation == id { opening = false; if !(error is CancellationError) { self.error = error.localizedDescription } } }
        }
    }
    private func openPending() {
        guard shell.loaded, let pending else { return }
        self.pending = nil
        call("openBook", pending)
    }
    func look(_ look: PageTurner.Look) { turner.look = look; files.pinned = look.motion != .scroll; if files.pinned { web.scrollView.contentOffset = .zero } }
    func restyle(_ style: Style) {
        guard style != self.style else { return }
        self.style = style
        if ready { call("setStyle", style) }
    }
    func close() {
        hardware.detach(); marks.close(); web.highlight = nil; LegacySelectionMenu.show(false)
        generation = UUID(); task?.cancel(); task = nil; opening = false
        web.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        web.stopLoading(); web.navigationDelegate = nil; files.book = nil
    }

    private var counts: PageCounts?
    private var pages: Pages?
    private struct Pages { let total: Int; let sections: [[Double]] }
    func turn(_ forward: Bool) { if ready { turner.turn(forward) } }
    func seek(_ fraction: Double) { jump("goToFraction(fraction)", ["fraction": fraction]) }
    func goBack() { jump("goBack()") }
    func go(to chapter: ReaderChapter) { jump("goToChapter(id)", ["id": chapter.id]) }
    func follow(_ note: Note) { self.note = nil; follow(note.href) }
    private func follow(_ href: String) { jump("goToLink(href)", ["href": href]) }
    private func jump(_ script: String, _ arguments: [String: Any] = [:]) {
        turner.jump { [weak self] in _ = await self?.ask("await reader." + script, arguments) }
    }
    private func ask(_ script: String, _ arguments: [String: Any]) async -> Any? {
        await withCheckedContinuation { continuation in
            web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { continuation.resume(returning: try? $0.get()) }
        }
    }

    private func listed(_ all: [BookAnnotation]) -> [Mark] {
        let list = all.map { Mark(id: $0.id, kind: $0.kind.rawValue, place: $0.location, color: $0.color, note: !$0.note.isEmpty) }
        drawn = Set(list)
        return list
    }
    private func draw(_ all: [BookAnnotation]) {
        let before = drawn, list = listed(all)
        if ready, drawn != before { call("setMarks", list) } else if !ready { drawn = before }
    }
    private func highlight(_ note: Bool) {
        Task {
            guard let passage = passage(await ask("return reader.highlight()", [:])) else { return }
            let mark = marks.highlight(passage)
            controls = false
            if note { marks.editing = mark } else { show(mark.id, await ask("return reader.boxOf(id)", ["id": mark.id])) }
        }
    }
    private func show(_ id: String, _ box: Any?) {
        guard let box = box as? [String: Double], let x = box["x"], let y = box["y"], let width = box["width"], let height = box["height"] else { return }
        controls = false
        marks.shown = .init(id: id, box: CGRect(x: x, y: y, width: width, height: height))
    }
    private func passage(_ value: Any?) -> ReaderMarks.Passage? {
        guard let value = value as? [String: Any], let place = value["place"] as? String, place.hasPrefix("epubcfi(") else { return nil }
        return .init(location: place, text: value["text"] as? String ?? "", chapter: value["chapter"] as? String ?? "", fraction: value["fraction"] as? Double ?? self.place.fraction, over: value["over"] as? [String] ?? [])
    }
    func bookmark() {
        guard bookmarks.isEmpty else { marks.remove(bookmarks: bookmarks); return }
        Task { if let page = passage(await ask("return reader.page()", [:])) { marks.bookmark(page) } }
    }
    func go(to mark: BookAnnotation) { controls = false; jump("goToMark(place, fraction)", ["place": mark.location, "fraction": mark.fraction]) }
    private var places: [Int: String] = [:]
    /// The controls would cover a match near the foot of the page.
    func go(to match: ReaderMatch) { controls = false; if let place = places[match.id] { jump("goToResult(place)", ["place": place]) } }
    func search(_ text: String) {
        searchID += 1; results = []; places = [:]; searched = text
        searching = !text.isEmpty
        call("search", searchID, text)
    }
    /// The chapter and the page a spot in the book falls on, for the scrubber.
    func describe(_ fraction: Double) -> ReaderSpot {
        let detail = page(at: fraction).map { NativeStrings.current("Page {0} of {1}", $0, pages?.total ?? 0) } ?? ReaderText.percent(fraction)
        guard let start = chapters.last(where: { ($0.start ?? 2) <= fraction + 1e-6 })?.start else { return .init(title: "", detail: detail) }
        // Chapters inside one file are only known to start where the file does, so which of them this is cannot be told.
        let same = chapters.filter { $0.start == start }
        guard let chapter = same.first, !same.dropFirst().contains(where: { $0.level <= chapter.level }) else { return .init(title: "", detail: detail) }
        return .init(title: chapter.title, detail: detail)
    }
    private func page(at fraction: Double) -> Int? {
        guard let pages, let index = pages.sections.lastIndex(where: { $0[0] <= fraction + 1e-9 }) else { return nil }
        let section = pages.sections[index], end = pages.sections.indices.contains(index + 1) ? pages.sections[index + 1][0] : 1
        let within = end > section[0] ? (fraction - section[0]) / (end - section[0]) : 0
        return min(pages.total, Int(section[1] + min(max(0, section[2] - 1), (within * section[2] + 1e-6).rounded(.down))) + 1)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let value = message.body as? [String: Any] else { return }
        if value["shell"] != nil { openPending() }
        if let items = value["contents"] as? [[String: Any]] {
            chapters = items.compactMap { item in
                guard let id = item["id"] as? Int, let title = item["title"] as? String, !title.isEmpty else { return nil }
                let start = item["start"] as? Double ?? -1
                return ReaderChapter(id: id, title: title, level: item["level"] as? Int ?? 0, start: start < 0 ? nil : start)
            }
            label()
            place.rightToLeft = value["rightToLeft"] as? Bool ?? false
            scrolls = value["scrolls"] as? Bool ?? false
            drawings = value["highlights"] as? Bool != true
            web.highlight = drawings ? nil : { [weak self] in self?.highlight($0) }
            LegacySelectionMenu.show(web.highlight != nil)
        }
        if let warned = value["warning"] as? Bool {
            locationWarning = warned ? NativeStrings.current("The saved location is not understood by this reader. It is kept until you choose a new passage.") : nil
        }
        if let moved = value["place"] as? [String: Any] { arrived(moved) }
        if value["ready"] != nil { ready = true; opening = false; error = nil; restarts = 0; if let style { call("setStyle", style) }; draw(marks.all); call("setControls", controls) }
        if let tapped = value["tapped"] as? String { touched(tapped) }
        if let mark = value["mark"] as? [String: Any], let id = mark["id"] as? String { show(id, mark["box"]) }
        if let order = value["order"] as? [String] { marks.rank(order) }
        if let here = value["bookmarks"] as? [String], here != bookmarks { bookmarks = here }
        if let selecting = value["selecting"] as? Bool { turner.selecting = selecting }
        if let href = value["follow"] as? String { follow(href) }
        if let counted = value["counted"] as? [String: Any] { counts?.add(counted) }
        if let counted = value["pages"] as? [String: Any] { numbered(counted) }
        if let source = (value["picture"] as? String)?.components(separatedBy: ";base64,").last, let data = Data(base64Encoded: source), let image = UIImage(data: data) {
            picture = Picture(image: image, caption: value["caption"] as? String ?? "")
        }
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
        if let failure = value["error"] as? String, !ready { opening = false; error = NativeStrings.current("This {0} could not be opened: {1}", source.ebook.format.uppercased(), failure) }
    }
    private func touched(_ part: String) {
        let preferences = ReaderPreferenceStore.shared.value
        guard part != "middle", turner.look.motion != .scroll else { controls.toggle(); return }
        controls = false
        turn((part == "right") != place.rightToLeft || preferences.bothMargins)
    }
    /// Every page is known, so the contents and the scrubber can name them.
    private func numbered(_ counted: [String: Any]) {
        guard let total = counted["total"] as? Int, let sections = counted["sections"] as? [[Double]], sections.allSatisfy({ $0.count == 3 }) else { return }
        pages = total > 0 ? Pages(total: total, sections: sections) : nil
        starts = Dictionary((counted["chapters"] as? [[Int]] ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }, uniquingKeysWith: { first, _ in first })
        label()
    }
    /// The page each chapter starts on, or how far into the book until the pages are known. Chapters inside one file
    /// then share the file's place, which only says something about the first of them.
    private func label() {
        var last: Double?
        chapters = chapters.map {
            var chapter = $0
            chapter.label = starts[chapter.id].map(String.init) ?? (chapter.start == last ? nil : chapter.start.map(ReaderText.percent))
            last = chapter.start ?? last
            return chapter
        }
    }
    private func arrived(_ moved: [String: Any]) {
        guard let fraction = moved["fraction"] as? Double, fraction.isFinite, (0...1).contains(fraction) else { return }
        let left = moved["left"] as? Int ?? -1, back = moved["back"] as? Double ?? -1, backPage = moved["backPage"] as? Int ?? 0, page = moved["page"] as? Int ?? 0, total = moved["pages"] as? Int ?? 0
        chapter = (moved["chapterID"] as? Int).flatMap { $0 < 0 ? nil : $0 }
        paired = moved["paired"] as? Bool ?? false
        var next = place
        next.fraction = fraction; next.chapter = moved["chapter"] as? String ?? ""
        next.position = page > 0 && total > 0 ? NativeStrings.current("Page {0} of {1}", page, total) : ReaderText.percent(fraction)
        next.footnote = left < 0 ? "" : left == 0 ? NativeStrings.current("Last page in chapter") : left == 1 ? NativeStrings.current("1 page left in chapter") : NativeStrings.current("{0} pages left in chapter", left)
        next.atStart = moved["atStart"] as? Bool ?? false; next.atEnd = moved["atEnd"] as? Bool ?? false
        next.back = back < 0 ? nil : backPage > 0 ? String(backPage) : self.page(at: back).map(String.init) ?? ReaderText.percent(back)
        place = next
        guard let location = moved["location"] as? String, validLocation(location) else { return }
        marks.shown = nil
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
        ready = false; opening = false; shell.stopped(); restarts += 1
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

/// How many pages each chapter fills, which takes a moment to find out and stays true for the same letters on the same
/// display. Losing the file only means counting again.
@MainActor private final class PageCounts {
    struct Count: Codable { let key: String; let pages: [Int]; let places: [String: Int] }
    private(set) var known: [Count]
    private let file: URL
    init(book: String) {
        let name = SHA256.hash(data: Data(book.utf8)).map { String(format: "%02x", $0) }.joined()
        file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ReaderPages/" + name + ".json")
        known = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Count].self, from: $0) } ?? []
    }
    func add(_ value: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value), let count = try? JSONDecoder().decode(Count.self, from: data) else { return }
        known = Array(([count] + known.filter { $0.key != count.key }).prefix(4))
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(known).write(to: file, options: .atomic)
    }
}

private struct BookCanvas: UIViewRepresentable {
    let turner: PageTurner
    func makeUIView(context: Context) -> PageTurner { turner }
    func updateUIView(_ turner: PageTurner, context: Context) {}
}

/// Scrolled text fades out before it reaches the camera and the home indicator.
private struct ScrollEdges: View {
    let color: Color
    let frame: StageFrame
    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [color, color.opacity(0)], startPoint: UnitPoint(x: 0.5, y: 0.45), endPoint: .bottom).frame(height: frame.text.top)
            Spacer(minLength: 0)
            LinearGradient(colors: [color.opacity(0), color], startPoint: .top, endPoint: .bottom).frame(height: frame.text.bottom)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct BookReader: View {
    private enum Panel: String, Identifiable { case contents, search, marks, settings; var id: String { rawValue } }
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @StateObject private var reading: BookReading
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @State private var panel: Panel?
    @State private var query = ""
    /// Where things go, known once the page is on the display.
    @State private var frame: StageFrame?
    private let store: ReadingStore
    init(source: ReadingSource, api: APIClient, store: ReadingStore, annotations: AnnotationStore) {
        self.store = store
        _reading = StateObject(wrappedValue: BookReading(source: source, api: api, store: store, annotations: annotations))
    }
    private var palette: ReaderPalette { preferences.value.palette(appearance) }
    private var style: BookReading.Style? { frame.map { .init(preferences.value, palette: palette, frame: $0, language: l10n.language) } }
    private var look: PageTurner.Look {
        let motion = preferences.value.pageMotion
        return .init(motion: motion == .scroll && !reading.scrolls ? .curl : motion, page: palette.page, dark: palette.dark, rightToLeft: reading.place.rightToLeft, paired: reading.paired)
    }
    var body: some View {
        ReaderStage(
            store: store, title: reading.source.title, palette: palette, controls: $reading.controls, ready: reading.ready,
            opening: l10n("Opening {0}…", reading.source.ebook.format.uppercased()), error: reading.error, retry: { if let style { reading.open(style) } },
            place: reading.place, warning: reading.locationWarning, savingError: reading.savingError ?? reading.marks.error,
            turn: reading.turn, seek: reading.seek, preview: reading.describe, goBack: reading.goBack,
            bookmarked: !reading.bookmarks.isEmpty, bookmark: reading.bookmark, ribbon: look.motion == .scroll || reading.drawings,
            tools: [
                .init(title: l10n("Contents"), symbol: "list.bullet", detail: ReaderText.percent(reading.place.fraction)) { panel = .contents },
                .init(title: l10n("Search"), symbol: "magnifyingglass") { panel = .search },
                .init(title: l10n(reading.drawings ? "Bookmarks" : "Bookmarks & Highlights"), symbol: reading.drawings ? "list.star" : "highlighter", detail: reading.marks.all.isEmpty ? "" : String(reading.marks.all.count)) { panel = .marks },
                .init(title: l10n("Themes & Settings"), symbol: "textformat.size") { panel = .settings },
            ]
        ) { frame in
            BookCanvas(turner: reading.turner).onAppear { self.frame = frame }.onChange(of: frame) { self.frame = $0 }
                .overlay(Group { if look.motion == .scroll { ScrollEdges(color: palette.pageColor, frame: frame) } })
                .overlay(HighlightControls(marks: reading.marks, palette: palette, clear: frame.text))
        }
            .sheet(item: $panel) { panel in
                switch panel {
                case .contents: ReaderContentsSheet(chapters: reading.chapters, current: reading.chapter) { reading.go(to: $0) }
                case .search: ReaderSearchSheet(query: $query, results: reading.results, searching: reading.searching, searched: reading.searched, search: reading.search) { reading.go(to: $0) }
                case .marks: ReaderMarksSheet(marks: reading.marks, highlights: !reading.drawings, place: { reading.describe($0.fraction).detail }) { reading.go(to: $0) }
                case .settings: ReaderThemeSheet(scrolls: reading.scrolls)
                }
            }
            .background(EmptyView().sheet(item: $reading.note) { note in NoteSheet(note: note.text) { reading.follow(note) } })
            .background(EmptyView().fullScreenCover(item: $reading.picture) { PictureViewer(image: $0.image, caption: $0.caption).nativeLocalization() })
            .readerMarkSheets(reading.marks)
            .readerHardware(reading.hardware, covered: panel != nil || reading.note != nil || reading.picture != nil || reading.marks.busy)
            .onChange(of: panel) { if $0 == .settings { reading.controls = false } }
            .onAppear { reading.look(look) }
            .onChange(of: look) { reading.look($0) }
            .onChange(of: style) { if let style = $0 { if reading.ready { reading.restyle(style) } else { reading.open(style) } } }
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
    @EnvironmentObject private var annotations: AnnotationStore
    var body: some View {
        Group {
            switch source.ebook.format {
            case "pdf": PDFReader(source: source, api: api, store: store, annotations: annotations)
            case "cbz", "cbr": ComicReader(source: source, api: api, store: store, annotations: annotations)
            default: BookReader(source: source, api: api, store: store, annotations: annotations)
            }
        }.nativeLocalization()
    }
}
