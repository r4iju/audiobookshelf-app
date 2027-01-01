import SwiftUI
import PDFKit

@MainActor private final class RestoringPDFView: PDFView {
    var restorePage: PDFPage?
    var restored: (() -> Void)?
    var resized: (() -> Void)?
    private var laidOut = CGSize.zero
    /// The stage already keeps the page clear of the display's edges.
    override var safeAreaInsets: UIEdgeInsets { .zero }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if laidOut != bounds.size { laidOut = bounds.size; resized?() }
        guard let page = restorePage else { return }
        restorePage = nil
        go(to: page)
        accessibilityValue = page.string
        restored?()
    }
}

/// PDFKit's own gestures keep a tap recognizer busy for up to 0.4 s, and it misses the next tap. This one never finishes, so it hears every tap.
private final class MarginTap: UIGestureRecognizer {
    var tapped: ((CGPoint) -> Void)?
    private var start: (point: CGPoint, time: TimeInterval)?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        start = event.allTouches?.count == 1 ? touches.first.map { ($0.location(in: view), $0.timestamp) } : nil
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if let start, let now = touches.first?.location(in: view), hypot(now.x - start.point.x, now.y - start.point.y) > 10 { self.start = nil }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let start, let touch = touches.first, event.allTouches?.count == 1, touch.timestamp - start.time < 0.5 { tapped?(start.point) }
        start = nil
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { start = nil }
    override func reset() { start = nil }
}

@MainActor private final class PDFReading: NSObject, ObservableObject, UIGestureRecognizerDelegate {
    @Published private(set) var document: PDFDocument?
    @Published private(set) var page = 1
    @Published private(set) var count = 0
    @Published private(set) var rotation = 0
    @Published private(set) var error: String?
    @Published private(set) var savingError: String?
    @Published private(set) var locationWarning: String?
    @Published private(set) var chapters: [ReaderChapter] = []
    @Published private(set) var back: Int?
    @Published private(set) var results: [ReaderMatch] = []
    @Published private(set) var searching = false
    @Published private(set) var searched = ""
    @Published private(set) var paired = false
    @Published var controls = true
    @Published var continuous = UserDefaults.standard.bool(forKey: "previewPDFContinuous") {
        didSet { UserDefaults.standard.set(continuous, forKey: "previewPDFContinuous"); configureDisplay() }
    }
    private var unknownLocation = false
    private weak var view: RestoringPDFView?
    let source: ReadingSource
    let hardware = ReaderHardware()
    private let api: APIClient
    private let store: ReadingStore
    private var observer: NSObjectProtocol?
    private var originalRotations: [Int] = []
    private var selections: [PDFSelection] = []
    private var find: Task<Void, Never>?
    private var restoring = false
    private var opening: Task<Void, Never>?
    private var openingID = UUID()
    var displayedRotation: Int { document?.page(at: page - 1)?.rotation ?? rotation }
    init(source: ReadingSource, api: APIClient, store: ReadingStore) { self.source = source; self.api = api; self.store = store }
    func open() {
        guard document == nil, opening == nil else { return }
        let id = UUID(); openingID = id; error = nil
        opening = Task {
            await load(id: id)
            if openingID == id { opening = nil }
        }
    }
    func close() {
        openingID = UUID(); opening?.cancel(); opening = nil; find?.cancel()
        hardware.detach()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil; view = nil
    }
    private func load(id: UUID) async {
        do {
            let (data, saved) = try await source.load(api: api, store: store)
            guard !Task.isCancelled, openingID == id else { throw CancellationError() }
            guard let document = PDFDocument(data: data), document.pageCount > 0, !document.isLocked else { throw ReaderFailure.invalidPDF }
            count = document.pageCount
            let location = saved?.location ?? ""
            let restoredPage = Int(location)
            unknownLocation = !location.isEmpty && !(restoredPage.map { (1...count).contains($0) } ?? false)
            locationWarning = unknownLocation ? NativeStrings.current("The saved location is not understood by this reader. It is kept until you choose a new passage.") : nil
            page = unknownLocation ? 1 : restoredPage ?? 1
            rotation = saved?.rotation ?? 0
            originalRotations = (0..<count).map { document.page(at: $0)?.rotation ?? 0 }
            for index in 0..<count { document.page(at: index)?.rotation = (originalRotations[index] + rotation) % 360 }
            chapters = Self.outline(document)
            guard openingID == id else { return }
            self.document = document
            error = nil
        } catch { if openingID == id, !(error is CancellationError) { self.error = error.localizedDescription } }
    }
    private static func outline(_ document: PDFDocument) -> [ReaderChapter] {
        var chapters: [ReaderChapter] = []
        func visit(_ outline: PDFOutline, _ level: Int) {
            for index in 0..<outline.numberOfChildren where chapters.count < 5000 {
                guard let child = outline.child(at: index) else { continue }
                let target = (child.destination ?? (child.action as? PDFActionGoTo)?.destination)?.page.map { document.index(for: $0) }
                let known = target.flatMap { $0 == NSNotFound ? nil : $0 }
                let title = child.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !title.isEmpty {
                    chapters.append(ReaderChapter(id: chapters.count, title: title, level: level, start: known.map { Double($0) / Double(max(document.pageCount, 1)) }, label: known.map { String($0 + 1) }))
                }
                if level < 6 { visit(child, level + 1) }
            }
        }
        if let root = document.outlineRoot { visit(root, 0) }
        return chapters
    }
    var chapter: ReaderChapter? { chapter(at: page) }
    func chapter(at page: Int) -> ReaderChapter? { chapters.last { ($0.label.flatMap(Int.init) ?? .max) <= page } }
    func attach(_ view: RestoringPDFView) {
        self.view = view
        restoring = true
        view.document = document
        view.resized = { [weak self] in self?.configureDisplay() }
        let margin = MarginTap(); margin.delegate = self; margin.tapped = { [weak self] in self?.tapped(at: $0) }
        view.addGestureRecognizer(margin)
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped(_:))); single.delegate = self
        let double = UITapGestureRecognizer(target: self, action: nil); double.numberOfTapsRequired = 2; double.delegate = self; double.cancelsTouchesInView = false
        single.require(toFail: double)
        view.addGestureRecognizer(single); view.addGestureRecognizer(double)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:))); swipe.direction = direction; swipe.delegate = self
            view.addGestureRecognizer(swipe)
        }
        hardware.attach(to: view) { [weak self] in self?.turn($0) }
        observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.changedPage() }
        }
    }
    private func configureDisplay() {
        guard let view, view.bounds.width > 0 else { return }
        let size = view.bounds.size, spread = ReaderPreferenceStore.shared.value.spread
        paired = !continuous && count > 1 && size.width > size.height && (spread == "always" || spread == "auto" && size.width >= 680)
        restoring = true
        view.displayDirection = continuous ? .vertical : .horizontal
        view.displaysAsBook = paired
        // Only a single page turns under the finger; pairs and the continuous strip lay themselves out.
        view.usePageViewController(!continuous && !paired, withViewOptions: [UIPageViewController.OptionsKey.interPageSpacing: 16])
        view.displayMode = continuous ? .singlePageContinuous : paired ? .twoUp : .singlePage
        view.autoScales = true
        view.restorePage = document?.page(at: page - 1)
        view.restored = { [weak self] in
            guard let self, let view = self.view else { return }
            view.minScaleFactor = view.scaleFactorForSizeToFit; view.maxScaleFactor = max(view.scaleFactorForSizeToFit * 6, 4)
            self.restoring = false
        }
        view.setNeedsLayout()
    }
    func rearrange() { configureDisplay() }
    var atEnd: Bool { (paired && page > 1 ? page - page % 2 + 1 : page) >= count }
    func turn(_ forward: Bool) {
        guard forward ? !atEnd : page > 1 else { return }
        // The cover stands alone, so pairs start on even pages.
        let step = !paired ? 1 : forward ? (page == 1 ? 1 : 2 - page % 2) : (page <= 3 ? page - 1 : 2 + page % 2)
        go(to: min(max(page + (forward ? step : -step), 1), count))
    }
    func jump(to number: Int) {
        guard number != page || unknownLocation, (1...max(count, 1)).contains(number) else { return }
        let origin = page
        go(to: number); back = origin == number ? nil : origin
    }
    func goBack() { if let back { go(to: back); self.back = nil } }
    func go(to number: Int) {
        guard number >= 1, number <= count, let target = document?.page(at: number - 1) else { return }
        unknownLocation = false
        view?.go(to: target); arrived(number, target)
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
        // Either page of a pair can be the current one; only leaving the pair is a move.
        if next == page || paired && !unknownLocation && next / 2 == page / 2 { return }
        unknownLocation = false
        arrived(next, current)
    }
    private func arrived(_ number: Int, _ current: PDFPage) {
        page = number
        if let origin = back, abs(origin - number) < 2 { back = nil }
        view?.accessibilityValue = current.string
        save()
    }
    private func save() {
        guard !unknownLocation else { return }
        locationWarning = nil
        do { try source.save(String(page), fraction: atEnd ? 1 : Double(page - 1) / Double(max(count, 1)), rotation: rotation, api: api, store: store); savingError = nil }
        catch { savingError = NativeStrings.current("Reading could not be saved on this device: {0}", error.localizedDescription) }
    }

    func search(_ text: String) {
        find?.cancel(); results = []; selections = []; searched = text; view?.highlightedSelections = nil
        guard !text.isEmpty, let document else { searching = false; return }
        searching = true
        find = Task {
            // Page by page, so a long document shows its first matches at once and a new query stops the old one.
            for index in 0..<count where results.count < 200 {
                guard !Task.isCancelled, let page = document.page(at: index) else { break }
                collect(text, in: page, number: index + 1)
                if index % 8 == 7 { await Task.yield() }
            }
            if !Task.isCancelled { searching = false }
        }
    }
    private func collect(_ text: String, in page: PDFPage, number: Int) {
        guard let content = page.string else { return }
        let whole = content as NSString
        var from = 0
        while from < whole.length, results.count < 200 {
            let found = whole.range(of: text, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], range: NSRange(location: from, length: whole.length - from))
            guard found.location != NSNotFound, found.length > 0, let selection = page.selection(for: found) else { return }
            let before = max(0, found.location - 48), end = NSMaxRange(found)
            func tidy(_ range: NSRange) -> String { whole.substring(with: whole.rangeOfComposedCharacterSequences(for: range)).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression) }
            selections.append(selection)
            results.append(ReaderMatch(id: results.count, heading: NativeStrings.current("Page {0} of {1}", number, count), before: tidy(NSRange(location: before, length: found.location - before)),
                                       match: tidy(found), after: tidy(NSRange(location: end, length: min(96, whole.length - end)))))
            from = end
        }
    }
    func go(to match: ReaderMatch) {
        guard selections.indices.contains(match.id), let target = selections[match.id].pages.first, let document else { return }
        jump(to: document.index(for: target) + 1)
        let selection = selections[match.id]
        selection.color = UIColor.systemYellow.withAlphaComponent(0.5)
        view?.highlightedSelections = [selection]
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        guard paired, let view, view.scaleFactor <= view.scaleFactorForSizeToFit * 1.05 else { return }
        controls = false; turn(gesture.direction == .left)
    }
    @objc private func tapped(_ gesture: UITapGestureRecognizer) { tapped(at: gesture.location(in: view)) }
    private func tapped(at point: CGPoint) {
        guard let view else { return }
        let across = point.x / max(view.bounds.width, 1)
        if view.areaOfInterest(for: point).contains(.linkArea) { return }
        guard turns(at: across) else { controls.toggle(); return }
        // PDFKit would zoom at the second of two quick taps.
        for case let tap as UITapGestureRecognizer in view.gestureRecognizers ?? [] where tap.numberOfTapsRequired == 2 { tap.isEnabled = false; tap.isEnabled = true }
        controls = false; turn(across > 0.8 || ReaderPreferenceStore.shared.value.bothMargins)
    }
    private func turns(at across: CGFloat) -> Bool {
        guard let view, !continuous, view.scaleFactor <= view.scaleFactorForSizeToFit * 1.05 else { return false }
        return across < 0.2 || across > 0.8
    }
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view, gesture is UITapGestureRecognizer || gesture is MarginTap else { return true }
        return turns(at: touch.location(in: view).x / max(view.bounds.width, 1)) == (gesture is MarginTap)
    }
    enum ReaderFailure: LocalizedError {
        case invalidPDF
        var errorDescription: String? { NativeStrings.current("This PDF could not be opened. It may be damaged or require a password. Check the original file and retry.") }
    }
}

private struct NativePDFCanvas: UIViewRepresentable {
    let reading: PDFReading
    func makeUIView(context: Context) -> RestoringPDFView {
        let view = RestoringPDFView()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "pdf-document"; view.accessibilityLabel = NativeStrings.current("PDF document")
        reading.attach(view)
        return view
    }
    func updateUIView(_ view: RestoringPDFView, context: Context) {}
}

private extension PDFDocument {
    /// Width over height of a page as it is shown.
    func ratio(_ index: Int) -> CGFloat {
        guard let page = page(at: index) else { return 0.7 }
        let box = page.bounds(for: .cropBox), turned = page.rotation % 180 != 0
        return (turned ? box.height : box.width) / max(turned ? box.width : box.height, 1)
    }
    @MainActor func thumbnail(_ index: Int) async -> UIImage? {
        await Task.yield()
        return Task.isCancelled ? nil : page(at: index)?.thumbnail(of: CGSize(width: 260, height: 360), for: .cropBox)
    }
}

struct PDFReader: View {
    private enum Panel: String, Identifiable { case contents, search, settings; var id: String { rawValue } }
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @StateObject private var reading: PDFReading
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @State private var requestedPage = ""
    @State private var query = ""
    @State private var panel: Panel?
    private let store: ReadingStore
    init(source: ReadingSource, api: APIClient, store: ReadingStore) {
        self.store = store
        _reading = StateObject(wrappedValue: PDFReading(source: source, api: api, store: store))
    }
    private var place: ReaderPlace {
        let text = reading.count == 0 ? "" : l10n("Page {0} of {1}", reading.page, reading.count)
        return ReaderPlace(fraction: reading.count > 1 ? Double(reading.page - 1) / Double(reading.count - 1) : 0, chapter: reading.chapter?.title ?? "", position: text, pageLabel: text,
                           atStart: reading.page <= 1, atEnd: reading.atEnd, back: reading.back.map { l10n("Page {0} of {1}", $0, reading.count) })
    }
    private func page(at fraction: Double) -> Int { Int((fraction * Double(max(reading.count - 1, 0))).rounded()) + 1 }
    var body: some View {
        ReaderStage(
            store: store, title: reading.source.title, palette: preferences.value.palette(appearance), controls: $reading.controls, ready: reading.document != nil,
            opening: l10n("Opening PDF…"), error: reading.error, retry: reading.open,
            place: place, warning: reading.locationWarning, savingError: reading.savingError,
            turn: reading.turn, seek: { reading.jump(to: page(at: $0)) }, preview: { ReaderSpot(title: reading.chapter(at: page(at: $0))?.title ?? "", detail: l10n("Page {0} of {1}", page(at: $0), reading.count)) }, goBack: reading.goBack,
            tools: [
                .init(title: l10n("Contents"), symbol: "list.bullet") { panel = .contents },
                .init(title: l10n("Search"), symbol: "magnifyingglass") { panel = .search },
                .init(title: l10n("Page actions"), symbol: "slider.horizontal.3") { panel = .settings },
            ]
        ) { frame in
            if reading.document != nil { NativePDFCanvas(reading: reading).padding(frame.picture) } else { Color.clear }
        }
            .sheet(item: $panel) { panel in
                switch panel {
                case .contents:
                    ReaderContentsSheet(chapters: reading.chapters, current: reading.chapter?.id,
                                        pages: reading.document.map { document in
                                            PageThumbnails(count: document.pageCount, page: reading.page - 1, ratio: document.ratio, picture: document.thumbnail) { reading.jump(to: $0 + 1) }
                                        }) { chapter in if let page = chapter.label.flatMap(Int.init) { reading.jump(to: page) } }
                case .search: ReaderSearchSheet(query: $query, results: reading.results, searching: reading.searching, searched: reading.searched, search: reading.search) { reading.go(to: $0) }
                case .settings: ReaderSettingsSheet(title: l10n("Page actions"), content: .pages) { actions }
                }
            }
            .readerHardware(reading.hardware, covered: panel != nil)
            .onChange(of: preferences.value.spread) { _ in reading.rearrange() }
            .onAppear { reading.open() }
            .onDisappear { reading.close() }
    }
    @ViewBuilder private var actions: some View {
        Section(header: Text(l10n("Go to page"))) {
            HStack {
                TextField(l10n("Page"), text: $requestedPage).keyboardType(.numberPad).accessibilityIdentifier("reader-page")
                Button(l10n("Go to page")) {
                    if let page = Int(requestedPage) { reading.jump(to: page) }
                    requestedPage = ""; panel = nil
                }.buttonStyle(BorderlessButtonStyle()).disabled(Int(requestedPage).map { $0 < 1 || $0 > reading.count } ?? true)
            }
        }
        Section(header: Text(l10n("Display"))) {
            HStack {
                Button(l10n("Rotate page")) { reading.rotate() }
                Spacer()
                Text(l10n("Rotation {0}°", reading.displayedRotation)).font(.callout.monospacedDigit()).foregroundColor(ShelfStyle.secondaryText)
            }
            Toggle(l10n("Continuous"), isOn: $reading.continuous).accessibilityLabel(l10n("Continuous"))
            if !reading.continuous {
                Picker(l10n("Pages"), selection: $preferences.value.spread) {
                    Text(l10n("Automatic")).tag("auto"); Text(l10n("Single page")).tag("none"); Text(l10n("Two pages")).tag("always")
                }
            }
        }
    }
}
