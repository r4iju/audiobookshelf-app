import SwiftUI
import WebKit
import UIKit
import ImageIO
import Combine

@MainActor private final class ComicReading: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    @Published private(set) var names: [String] = []
    @Published private(set) var page = 0
    @Published private(set) var error: String?
    @Published private(set) var savingError: String?
    @Published private(set) var locationWarning: String?
    @Published private(set) var details: [ReaderDetail] = []
    @Published private(set) var rightToLeft = false
    @Published private(set) var back: Int?
    @Published var controls = true
    let source: ReadingSource
    let marks: ReaderMarks
    private var changes: AnyCancellable?
    let hardware = ReaderHardware()
    private let api: APIClient
    private let store: ReadingStore
    private let files = ReaderFiles()
    /// Unpacks the archive; the pages themselves are drawn natively.
    private(set) lazy var web: WKWebView = { let web = files.makeWebView(self); web.navigationDelegate = self; return web }()
    private var shell: CheckedContinuation<Void, Never>?
    private var shellReady = false
    private var task: Task<Void, Never>?
    private var generation = UUID()
    /// What each page is called in saved places, which count pages in an order every client shares.
    private var numbers: [Int] = []
    private var settling: Task<Void, Never>?
    private let images = NSCache<NSNumber, UIImage>()
    private var loading: [Int: Task<UIImage, Error>] = [:]
    /// Set by the pager while it is on screen.
    var show: ((Int, Bool) -> Void)?
    /// How many pages are side by side.
    var span = 1
    init(source: ReadingSource, api: APIClient, store: ReadingStore, annotations: AnnotationStore) {
        self.source = source; self.api = api; self.store = store
        marks = ReaderMarks(source: source, api: api, store: annotations)
        super.init()
        images.countLimit = 8
        changes = marks.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    var ready: Bool { !names.isEmpty && error == nil }
    func open() {
        guard task == nil, names.isEmpty else { return }
        let id = UUID(); generation = id
        error = nil
        marks.open()
        if !shellReady { web.load(URLRequest(url: ReaderFiles.page)) }
        task = Task {
            defer { if generation == id { task = nil } }
            do {
                let (data, saved) = try await source.load(api: api, store: store)
                files.book = data
                if !shellReady { await withCheckedContinuation { shell = $0 } }
                let book = try await call("return await reader.openComic(format)", ["format": source.ebook.format]) as? [String: Any]
                guard generation == id, let pages = book?["pages"] as? [String], !pages.isEmpty else { throw CancellationError() }
                details = (book?["details"] as? [[String: String]] ?? []).enumerated().map { .init(id: $0.offset, title: $0.element["title"] ?? "", value: $0.element["value"] ?? "") }
                rightToLeft = book?["rightToLeft"] as? Bool ?? false
                let order = book?["numbers"] as? [Int] ?? []
                numbers = order.count == pages.count ? order : Array(1...pages.count)
                let location = saved?.location ?? ""
                let shared = book?["shared"] as? [Bool] ?? []
                // A page that borrows its number must not stand in for the page the number belongs to.
                let known = Int(location).flatMap { number in
                    zip(numbers, shared).enumerated().first { $0.element == (number, true) }?.offset ?? numbers.firstIndex(of: number)
                }
                locationWarning = location.isEmpty || known != nil ? nil : NativeStrings.current("The saved location is not understood by this reader. It is kept until you choose a new passage.")
                page = known ?? 0
                try await confirmReadable(pages.count)
                names = pages
            } catch { if !(error is CancellationError), generation == id { self.error = NativeStrings.current("This {0} could not be opened: {1}", source.ebook.format.uppercased(), Self.describe(error)) } }
        }
    }
    /// A damaged page must not keep the rest of the comic closed.
    private func confirmReadable(_ count: Int) async throws {
        var failure: Error?
        for index in (0..<count).sorted(by: { abs($0 - page) < abs($1 - page) }) {
            do { _ = try await image(index); return } catch { failure = failure ?? error }
            try Task.checkCancellation()
        }
        if let failure { throw failure }
    }
    func close() {
        hardware.detach(); marks.close(); show = nil
        generation = UUID(); task?.cancel(); stopLoading()
        shell?.resume(); shell = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        web.stopLoading(); files.book = nil
    }
    private func stopLoading() {
        settling?.cancel(); loading.values.forEach { $0.cancel() }; loading = [:]; lastPage = nil
    }
    private var lastPage: Task<UIImage, Error>?
    /// One page at a time, and only near the open one, so jumping through a comic never piles up full-size scans.
    private func checkWanted(_ index: Int) throws {
        try Task.checkCancellation()
        if ready, abs(index - page) > 6 { throw CancellationError() }
    }
    func image(_ index: Int) async throws -> UIImage {
        if let image = images.object(forKey: NSNumber(value: index)) { return image }
        if let task = loading[index] { return try await task.value }
        let previous = lastPage
        let task = Task { () -> UIImage in
            _ = await previous?.result
            try checkWanted(index)
            guard let text = try await call("return await reader.comicPage(index)", ["index": index]) as? String else { throw CancellationError() }
            try checkWanted(index)
            return try await Task.detached(priority: .userInitiated) { try Self.decode(text) }.value
        }
        loading[index] = task; lastPage = task
        defer { if loading[index] == task { loading[index] = nil } }
        let image = try await task.value
        images.setObject(image, forKey: NSNumber(value: index))
        return image
    }
    private let thumbnails = NSCache<NSNumber, UIImage>()
    private var lastThumbnail: Task<UIImage?, Never>?
    /// Pages are unpacked one after another, so a long comic's thumbnails never pile up full-size scans in memory.
    func thumbnail(_ index: Int) async -> UIImage? {
        let key = NSNumber(value: index)
        if let image = thumbnails.object(forKey: key) { return image }
        let previous = lastThumbnail
        let task = Task { () -> UIImage? in
            _ = await previous?.value
            guard !Task.isCancelled, let text = try? await call("return await reader.comicPage(index)", ["index": index]) as? String else { return nil }
            return try? await Task.detached(priority: .utility) { try Self.decode(text, limit: 360) }.value
        }
        lastThumbnail = task
        let image = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if let image { thumbnails.setObject(image, forKey: key) }
        return image
    }
    /// Scans can be far larger than any screen; the limit keeps detail for zooming without exhausting memory.
    private nonisolated static func decode(_ text: String, limit: Int = 4096) throws -> UIImage {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: limit] as CFDictionary
        guard let data = Data(base64Encoded: text), let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { throw Failure.undecodable }
        return UIImage(cgImage: image)
    }
    private enum Failure: LocalizedError {
        case undecodable
        var errorDescription: String? { NativeStrings.current("The comic page could not be decoded") }
    }
    private static func describe(_ error: Error) -> String {
        ((error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String)?.replacingOccurrences(of: "Error: ", with: "") ?? error.localizedDescription
    }
    private func call(_ script: String, _ arguments: [String: Any]) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { continuation.resume(with: $0.map { $0 as Any? }) }
        }
    }

    /// The first page in view. The cover stands alone, so pairs start on odd indices.
    private var lead: Int { span == 2 && page > 0 ? page - (page - 1) % 2 : page }
    private var next: Int { lead + (lead == 0 ? 1 : span) }
    var atEnd: Bool { next >= names.count }
    func turn(_ forward: Bool) {
        let target = forward ? next : max(lead - span, lead == 0 ? -1 : 0)
        if names.indices.contains(target) { show?(target, true); arrived(target) }
    }
    func jump(to index: Int) {
        guard names.indices.contains(index), index != page || locationWarning != nil else { return }
        let origin = page
        show?(index, false); arrived(index); back = origin == index ? nil : origin
    }
    func goBack() { if let back { jump(to: back); self.back = nil } }
    func arrived(_ index: Int) {
        guard index != page || locationWarning != nil else { return }
        page = index
        if let origin = back, abs(origin - index) < 2 { back = nil }
        settling?.cancel()
        // Only pages that could be shown count as read.
        settling = Task {
            guard !Task.isCancelled, page == index else { return }
            for shown in lead..<min(next, names.count) where (try? await image(shown)) != nil {
                guard !Task.isCancelled, page == index else { return }
                locationWarning = nil
                save(shown)
                return
            }
        }
    }
    private func save(_ shown: Int) {
        do { try source.save(String(numbers[shown]), fraction: atEnd ? 1 : Double(shown) / Double(names.count), api: api, store: store); savingError = nil }
        catch { savingError = NativeStrings.current("Reading could not be saved: {0}", error.localizedDescription) }
    }

    // MARK: Bookmarks

    /// The page a bookmark is on. It counts all pages, since saved places give pages of different picture formats the same number.
    func index(of mark: BookAnnotation) -> Int? { Int(mark.location).flatMap { names.indices.contains($0 - 1) ? $0 - 1 : nil } }
    var bookmarks: [String] { marks.all.filter { index(of: $0).map { (lead..<next).contains($0) } ?? false }.map(\.id) }
    func bookmark() {
        let here = bookmarks
        guard here.isEmpty else { marks.remove(bookmarks: here); return }
        if names.indices.contains(lead) { marks.bookmark(.init(location: String(lead + 1), text: "", chapter: "", fraction: Double(lead) / Double(max(names.count, 1)))) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, (message.body as? [String: Any])?["shell"] != nil else { return }
        shellReady = true; shell?.resume(); shell = nil
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler([ReaderFiles.scheme, "blob", "about"].contains(action.request.url?.scheme ?? "") ? .allow : .cancel)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        shellReady = false; names = []; task?.cancel(); task = nil; stopLoading()
        error = NativeStrings.current("The reader stopped. Close and reopen the book to restore your passage.")
    }
}

/// One page, or two side by side, that pinches, double-taps and pans.
private final class ComicSheetController: UIViewController, UIScrollViewDelegate {
    let indices: [Int]
    private let reading: ComicReading
    private let fitsWidth: Bool
    private let scroll = UIScrollView()
    private let content = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var pictures: [UIImageView] = []
    private var laidOut = CGSize.zero
    private var loading: Task<Void, Never>?
    init(indices: [Int], reading: ComicReading, fitsWidth: Bool) { self.indices = indices; self.reading = reading; self.fitsWidth = fitsWidth; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { nil }
    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.delegate = self; scroll.frame = view.bounds; scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.contentInsetAdjustmentBehavior = .never; scroll.showsHorizontalScrollIndicator = false; scroll.maximumZoomScale = 5
        view.addSubview(scroll); scroll.addSubview(content)
        spinner.center = view.center; spinner.autoresizingMask = [.flexibleTopMargin, .flexibleBottomMargin, .flexibleLeftMargin, .flexibleRightMargin]
        view.addSubview(spinner); spinner.startAnimating()
        loading = Task { [weak self, indices, reading] in
            var images: [UIImage?] = []
            for index in indices { images.append(try? await reading.image(index)) }
            if let size = images.compactMap({ $0?.size }).first { self?.present(images, size: size) } else { self?.fail() }
        }
    }
    deinit { loading?.cancel() }
    /// A damaged page leaves a gap of the other page's `size`, so its neighbour can still be read.
    private func present(_ images: [UIImage?], size: CGSize) {
        spinner.stopAnimating()
        pictures = zip(indices, images).map { index, image in
            let picture = UIImageView(image: image ?? Self.gap(size))
            picture.contentMode = .scaleAspectFit; picture.isAccessibilityElement = true
            picture.accessibilityTraits = .image; picture.accessibilityLabel = image == nil ? NativeStrings.current("The comic page could not be decoded") : reading.names.indices.contains(index) ? (reading.names[index] as NSString).lastPathComponent : nil
            content.addSubview(picture)
            return picture
        }
        laidOut = .zero; view.setNeedsLayout()
    }
    private static func gap(_ size: CGSize) -> UIImage {
        let canvas = CGSize(width: 600 * size.width / size.height, height: 600), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            UIImage(systemName: "exclamationmark.triangle")?.withTintColor(.systemGray).draw(in: CGRect(x: canvas.width / 2 - 24, y: 276, width: 48, height: 48))
        }
    }
    private func fail() {
        spinner.stopAnimating()
        let label = UILabel(); label.text = NativeStrings.current("The comic page could not be decoded"); label.numberOfLines = 0; label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .callout); label.textColor = .secondaryLabel
        label.frame = view.bounds.insetBy(dx: 32, dy: 32); label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(label)
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard laidOut != view.bounds.size, !pictures.isEmpty, view.bounds.width > 0 else { return }
        laidOut = view.bounds.size
        scroll.zoomScale = 1
        let height = pictures.compactMap { $0.image?.size.height }.max() ?? 1
        let widths = pictures.map { ($0.image?.size.width ?? 1) * height / max($0.image?.size.height ?? 1, 1) }
        let whole = CGSize(width: widths.reduce(0, +), height: height)
        let fit = fitsWidth ? laidOut.width / whole.width : min(laidOut.width / whole.width, laidOut.height / whole.height)
        var x: CGFloat = 0
        for (picture, width) in reading.rightToLeft ? Array(zip(pictures, widths).reversed()) : Array(zip(pictures, widths)) {
            picture.frame = CGRect(x: x, y: 0, width: width * fit, height: height * fit); x += width * fit
        }
        content.frame = CGRect(origin: .zero, size: CGSize(width: x, height: height * fit))
        scroll.contentSize = content.frame.size
        centre()
        if fitsWidth { scroll.contentOffset = CGPoint(x: -scroll.contentInset.left, y: -scroll.contentInset.top) }
    }
    private func centre() {
        let x = max(0, (scroll.bounds.width - content.frame.width) / 2), y = max(0, (scroll.bounds.height - content.frame.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }
    var zoomed: Bool { scroll.zoomScale > 1.01 }
    func zoom(at point: CGPoint) {
        if zoomed { scroll.setZoomScale(1, animated: true); return }
        let spot = view.convert(point, to: content), size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
        scroll.zoom(to: CGRect(x: spot.x - size.width / 2, y: spot.y - size.height / 2, width: size.width, height: size.height), animated: true)
    }
}

private final class ComicPager: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
    private let reading: ComicReading
    private var preferences: ReaderPreferences
    private var spreads: [[Int]] = []
    private var laidOut = CGSize.zero
    private var sliding = false
    private var preparing: Task<Void, Never>?
    init(reading: ComicReading, preferences: ReaderPreferences) {
        self.reading = reading; self.preferences = preferences
        super.init(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 16])
        dataSource = self; delegate = self
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = reading.source.ebook.format + "-document"
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:))); double.numberOfTapsRequired = 2; double.delegate = self
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped(_:))); single.require(toFail: double)
        view.addGestureRecognizer(double); view.addGestureRecognizer(single)
        reading.show = { [weak self] in self?.show($0, animated: $1) }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if laidOut != view.bounds.size, view.bounds.width > 0 { laidOut = view.bounds.size; arrange() }
    }
    func update(_ next: ReaderPreferences) {
        guard next.fit != preferences.fit || next.spread != preferences.spread else { return }
        preferences = next
        if laidOut != .zero { arrange() }
    }
    private func arrange() {
        let wide = laidOut.width > laidOut.height && (preferences.spread == "always" || preferences.spread == "auto" && laidOut.width >= 680)
        let count = reading.names.count
        // A cover stands alone, as it does in print, so the pages after it face each other correctly.
        spreads = wide ? [[0]] + stride(from: 1, to: count, by: 2).map { Array($0..<min($0 + 2, count)) } : (0..<count).map { [$0] }
        reading.span = wide ? 2 : 1
        show(reading.page, animated: false)
    }
    private func controller(_ spread: Int) -> UIViewController? {
        guard spreads.indices.contains(spread) else { return nil }
        return ComicSheetController(indices: spreads[spread], reading: reading, fitsWidth: preferences.fit == "width")
    }
    private func position(_ controller: UIViewController?) -> Int? { (controller as? ComicSheetController).flatMap { sheet in spreads.firstIndex(of: sheet.indices) } }
    private func show(_ page: Int, animated: Bool) {
        guard let target = spreads.firstIndex(where: { $0.contains(page) }), let controller = controller(target) else { return }
        let forward = target >= (position(viewControllers?.first) ?? 0)
        // A page asked for while another still slides in takes its place at once.
        sliding = animated && !sliding && !UIAccessibility.isReduceMotionEnabled
        setViewControllers([controller], direction: forward == !reading.rightToLeft ? .forward : .reverse, animated: sliding) { [weak self] _ in self?.sliding = false }
        prepare(around: target)
    }
    private func prepare(around spread: Int) {
        preparing?.cancel()
        let pages = [spread + 1, spread - 1].filter(spreads.indices.contains).flatMap { spreads[$0] }
        preparing = Task { [reading] in
            for page in pages where !Task.isCancelled { _ = try? await reading.image(page) }
        }
    }
    deinit { preparing?.cancel() }
    private func neighbour(_ controller: UIViewController, _ step: Int) -> UIViewController? { position(controller).flatMap { self.controller($0 + (reading.rightToLeft ? -step : step)) } }
    func pageViewController(_ pager: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? { neighbour(controller, -1) }
    func pageViewController(_ pager: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? { neighbour(controller, 1) }
    func pageViewController(_ pager: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let spread = position(viewControllers?.first), let page = spreads[spread].first else { return }
        reading.controls = false; reading.arrived(page); prepare(around: spread)
    }
    private var sheet: ComicSheetController? { viewControllers?.first as? ComicSheetController }
    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) { if let sheet { sheet.zoom(at: gesture.location(in: sheet.view)) } }
    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        let across = gesture.location(in: view).x / max(view.bounds.width, 1)
        guard turns(at: across) else { reading.controls.toggle(); return }
        reading.controls = false
        reading.turn((across > 0.75) != reading.rightToLeft || ReaderPreferenceStore.shared.value.bothMargins)
    }
    private func turns(at across: CGFloat) -> Bool { sheet?.zoomed != true && (across < 0.25 || across > 0.75) }
    /// Two quick taps in the margin are two turns.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        (gesture as? UITapGestureRecognizer)?.numberOfTapsRequired != 2 || !turns(at: touch.location(in: view).x / max(view.bounds.width, 1))
    }
}

private struct ComicCanvas: UIViewControllerRepresentable {
    let reading: ComicReading
    let preferences: ReaderPreferences
    func makeUIViewController(context: Context) -> ComicPager { ComicPager(reading: reading, preferences: preferences) }
    func updateUIViewController(_ pager: ComicPager, context: Context) { pager.update(preferences) }
}
private struct ComicArchiveCanvas: UIViewRepresentable {
    let reading: ComicReading
    func makeUIView(context: Context) -> WKWebView { reading.web }
    func updateUIView(_ web: WKWebView, context: Context) {}
}

struct ComicReader: View {
    private enum Panel: String, Identifiable { case contents, marks, settings; var id: String { rawValue } }
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @StateObject private var reading: ComicReading
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @State private var panel: Panel?
    private let store: ReadingStore
    init(source: ReadingSource, api: APIClient, store: ReadingStore, annotations: AnnotationStore) {
        self.store = store
        _reading = StateObject(wrappedValue: ComicReading(source: source, api: api, store: store, annotations: annotations))
    }
    private var count: Int { reading.names.count }
    private var place: ReaderPlace {
        let text = count == 0 ? "" : l10n("Page {0} of {1}", reading.page + 1, count)
        return ReaderPlace(fraction: count > 1 ? Double(reading.page) / Double(count - 1) : 0, position: text, pageLabel: text,
                           atStart: reading.page == 0, atEnd: reading.atEnd, rightToLeft: reading.rightToLeft, back: reading.back.map { l10n("Page {0} of {1}", $0 + 1, count) })
    }
    private func page(at fraction: Double) -> Int { Int((fraction * Double(max(count - 1, 0))).rounded()) }
    var body: some View {
        ReaderStage(
            store: store, title: reading.source.title, palette: preferences.value.palette(appearance), controls: $reading.controls, ready: reading.ready,
            opening: l10n("Opening {0}…", reading.source.ebook.format.uppercased()), error: reading.error, retry: reading.open,
            place: place, warning: reading.locationWarning, savingError: reading.savingError ?? reading.marks.error,
            turn: reading.turn, seek: { reading.jump(to: page(at: $0)) }, preview: { ReaderSpot(title: "", detail: l10n("Page {0} of {1}", page(at: $0) + 1, count)) }, goBack: reading.goBack,
            bookmarked: !reading.bookmarks.isEmpty, bookmark: reading.bookmark,
            tools: [
                .init(title: l10n("Contents"), symbol: "list.bullet") { panel = .contents },
                .init(title: l10n("Bookmarks"), symbol: "list.star", detail: reading.marks.all.isEmpty ? "" : String(reading.marks.all.count)) { panel = .marks },
                .init(title: l10n("Reading settings"), symbol: "slider.horizontal.3") { panel = .settings },
            ]
        ) { frame in
            ZStack {
                ComicArchiveCanvas(reading: reading).frame(width: 1, height: 1).opacity(0.01).accessibilityHidden(true).allowsHitTesting(false)
                if count > 0 { ComicCanvas(reading: reading, preferences: preferences.value).padding(frame.picture) }
            }
        }
            .sheet(item: $panel) { panel in
                switch panel {
                case .contents:
                    ReaderContentsSheet(chapters: [], current: nil, details: reading.details,
                                        pages: PageThumbnails(count: count, page: reading.page, name: { (reading.names[$0] as NSString).lastPathComponent }, picture: reading.thumbnail) { reading.jump(to: $0) }) { _ in }
                case .marks: ReaderMarksSheet(marks: reading.marks, highlights: false, place: { mark in reading.index(of: mark).map { l10n("Page {0} of {1}", $0 + 1, count) } ?? "" }) { if let index = reading.index(of: $0) { reading.jump(to: index) } }
                case .settings: ReaderSettingsSheet(title: l10n("Reading settings"), content: .comic) { EmptyView() }
                }
            }
            .readerHardware(reading.hardware, covered: panel != nil)
            .onAppear {
                reading.hardware.attach(to: reading.web) { [weak reading] forward in if reading?.ready == true { reading?.turn(forward) } }
                reading.open()
            }
            .onDisappear { reading.close() }
    }
}
