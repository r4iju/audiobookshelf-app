import SwiftUI
import WebKit
import UIKit
import CryptoKit
import Combine

private struct EPUBPreferences: Codable, Equatable {
    var theme = "dark"
    var font = "serif"
    var scale = 100.0
    var spacing = 160.0
    var stroke = 0.0
    var spread = "auto"
    var fit: String? = nil
    var keepAwake = false
    var volume = "enabled"
    var volumeWhileListening = false
}

@MainActor private final class EPUBReading: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    struct Chapter: Identifiable { var id: String { href }; let title: String; let href: String }
    @Published var chapters: [Chapter] = []
    @Published var ready = false
    @Published var error: String?
    @Published var savingError: String?
    private var preferenceChanges: AnyCancellable?
    private var preferences: EPUBPreferences { EPUBPreferenceStore.shared.value }
    @Published var locationWarning: String?
    @Published var status = ""
    @Published var results: [Chapter] = []
    struct Detail: Identifiable { let id: Int; let title: String; let value: String }
    @Published var details: [Detail] = []
    let source: ReadingSource
    var isComic: Bool { ["cbz", "cbr"].contains(source.ebook.format) }
    let api: APIClient
    let store: ReadingStore
    weak var web: WKWebView?
    private let volume = ReaderVolume()
    private var listening = false
    private var active = true
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var shellReady = false
    private var previousIdleTimer: Bool?
    private var payload: Payload?
    private var locationCache: URL?
    private struct Payload: Encodable { let format: String; let data: String; let location: String?; let preferences: EPUBPreferences; let cache: String? }
    init(source: ReadingSource, api: APIClient, store: ReadingStore) {
        self.source = source; self.api = api; self.store = store
        super.init()
        preferenceChanges = EPUBPreferenceStore.shared.$value.dropFirst().sink { [weak self] value in
            guard let self else { return }
            if let payload = self.payload { self.payload = Payload(format: payload.format, data: payload.data, location: payload.location, preferences: value, cache: payload.cache) }
            self.call("preferences", value)
            self.applyAwakePreference(value)
            self.configureVolume(value)
        }
    }
    func attach(_ web: WKWebView) {
        self.web = web
        previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
        applyAwakePreference()
        volume.attach(to: web) { [weak self] up in
            guard let self, self.ready else { return }
            self.call("turn", self.preferences.volume == "mirrored" ? up : !up)
        }
        configureVolume()
        web.navigationDelegate = self
        guard let url = Bundle.main.url(forResource: "reader", withExtension: "html", subdirectory: "ReaderAssets") else { error = NativeStrings.current("The local reader resources are missing."); return }
        web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        open()
    }
    func open() {
        guard task == nil else { return }
        let id = UUID(); generation = id
        if error != nil { error = nil }
        task = Task {
            defer { if generation == id { task = nil } }
            do {
                if source.fileID == nil {
                    if let progress = source.progress { try store.adopt(progress, account: source.account, itemID: source.itemID, format: source.ebook.format) }
                    if source.file == nil { await store.reconcile(api: api, account: source.account, itemID: source.itemID, format: source.ebook.format) }
                }
                guard try await api.currentAccount() == source.account else { throw CancellationError() }
                let data: Data
                if let file = source.file { data = try await Task.detached { try Data(contentsOf: file, options: .mappedIfSafe) }.value }
                else { data = try await api.ebookData(itemID: source.itemID, ebook: source.ebook) }
                try Task.checkCancellation()
                guard generation == id, try await api.currentAccount() == source.account else { throw CancellationError() }
                guard !data.isEmpty, data.count <= 256 * 1024 * 1024 else { throw ReaderFailure.invalid }
                let saved = store.position(account: source.account, itemID: source.itemID, format: source.ebook.format, fileID: source.fileID)
                let scope = try JSONEncoder().encode(source.account)
                let key = SHA256.hash(data: scope + data).map { String(format: "%02x", $0) }.joined()
                locationCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("NativeReading", isDirectory: true).appendingPathComponent("epubjs-0.3.88-" + key + ".json")
                let cached = locationCache.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
                payload = Payload(format: source.ebook.format, data: data.base64EncodedString(), location: saved?.location, preferences: preferences, cache: cached)
                if shellReady, let payload { call("openBook", payload) }
            } catch { if !(error is CancellationError), generation == id { self.error = error.localizedDescription } }
        }
    }
    func context(listening: Bool, active: Bool) {
        self.listening = listening; self.active = active; configureVolume()
    }
    private func configureVolume(_ updated: EPUBPreferences? = nil) {
        let preferences = updated ?? self.preferences
        volume.enabled(web != nil && active && preferences.volume != "none" && (preferences.volumeWhileListening || !listening))
    }
    private func applyAwakePreference(_ updated: EPUBPreferences? = nil) {
        let preferences = updated ?? self.preferences
        if let previousIdleTimer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimer || preferences.keepAwake }
    }
    func detach() {
        if let previousIdleTimer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimer }
        previousIdleTimer = nil
        volume.detach()
        generation = UUID(); task?.cancel(); task = nil
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        web?.stopLoading(); web = nil
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let value = message.body as? [String: Any] else { return }
        if value["shellReady"] as? Bool == true { shellReady = true; if let payload { call("openBook", payload) } }
        if value["ready"] as? Bool == true { ready = true; error = nil }
        if let cache = value["cache"] as? String, cache.utf8.count < 4_000_000, let locationCache {
            do {
                try FileManager.default.createDirectory(at: locationCache.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(cache.utf8).write(to: locationCache, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { /* Derived locations can be regenerated without changing the saved passage. */ }
        }
        if let failure = value["error"] as? String { error = NativeStrings.current("This {0} could not be opened: {1}", source.ebook.format.uppercased(), failure) }
        if let warning = value["warning"] as? String { locationWarning = warning.isEmpty ? nil : NativeStrings.current("The saved location is not understood by this reader. It is kept until you choose a new passage.") }
        if let page = value["page"] as? Int, let pages = value["pages"] as? Int { status = NativeStrings.current("Page {0} of {1}", page, pages) }
        if let items = value["details"] as? [[String: String]] {
            details = items.enumerated().compactMap { index, item in guard let title = item["title"], let value = item["value"] else { return nil }; return Detail(id: index, title: title, value: value) }
        }
        if let items = value["results"] as? [[String: String]] {
            results = items.compactMap { item in guard let title = item["title"], let href = item["href"] else { return nil }; return Chapter(title: title, href: href) }
        }
        if let items = value["chapters"] as? [[String: String]] {
            chapters = items.compactMap { item in guard let title = item["title"], let href = item["href"] else { return nil }; return Chapter(title: title, href: href) }
        }
        if let location = value["location"] as? String, validLocation(location), let fraction = value["fraction"] as? Double, fraction.isFinite, (0...1).contains(fraction) {
            do {
                try store.update(account: source.account, itemID: source.itemID, format: source.ebook.format, location: location, fraction: fraction, rotation: 0, fileID: source.fileID, progressGeneration: source.progressGeneration)
                store.sync(api: api)
                savingError = nil
            } catch { self.savingError = NativeStrings.current("Reading could not be saved: {0}", error.localizedDescription) }
        }
    }
    private func validLocation(_ location: String) -> Bool {
        switch source.ebook.format {
        case "epub": return location.hasPrefix("epubcfi(")
        case "mobi", "azw3": return location.range(of: "^mobi:1:[0-9]+:[0-9]+$", options: .regularExpression) != nil
        case "cbz", "cbr": return Int(location).map { $0 > 0 } ?? false
        default: return false
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let scheme = navigationAction.request.url?.scheme
        decisionHandler(["file", "blob", "about"].contains(scheme ?? "") ? .allow : .cancel)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { ready = false; error = NativeStrings.current("The reader stopped. Close and reopen the book to restore your passage.") }
    @objc func swiped(_ gesture: UISwipeGestureRecognizer) {
        guard ready else { return }
        call("turn", gesture.direction == .left)
    }
    func call<T: Encodable>(_ name: String, _ argument: T) {
        guard let data = try? JSONEncoder().encode(argument), let json = String(data: data, encoding: .utf8) else { return }
        web?.evaluateJavaScript(name + "(" + json + "); null;") { [weak self] _, error in
            if let error { self?.error = NativeStrings.current("The reader could not continue: {0}", error.localizedDescription) }
        }
    }
    private enum ReaderFailure: LocalizedError {
        case invalid
        var errorDescription: String? { NativeStrings.current("This document is empty or too large to open.") }
    }
}

private struct EPUBCanvas: UIViewRepresentable {
    let reading: EPUBReading
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(reading, name: "reader")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.accessibilityIdentifier = reading.source.ebook.format + "-document"
        for direction: UISwipeGestureRecognizer.Direction in [.left, .right] {
            let gesture = UISwipeGestureRecognizer(target: reading, action: #selector(EPUBReading.swiped(_:)))
            gesture.direction = direction
            gesture.cancelsTouchesInView = false
            web.addGestureRecognizer(gesture)
        }
        reading.attach(web)
        return web
    }
    func makeCoordinator() -> EPUBReading { reading }
    func updateUIView(_ web: WKWebView, context: Context) {}
    static func dismantleUIView(_ web: WKWebView, coordinator: EPUBReading) { coordinator.detach() }
}

struct EPUBReader: View {
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var player: ApplePlayback
    @Environment(\.presentationMode) private var presentation
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var reading: EPUBReading
    @ObservedObject private var store: ReadingStore
    @State private var contents = false
    @State private var settings = false
    @State private var searching = false
    @State private var query = ""
    @Environment(\.nativeStrings) private var l10n
    init(source: ReadingSource, api: APIClient, store: ReadingStore) {
        self.store = store
        _reading = StateObject(wrappedValue: EPUBReading(source: source, api: api, store: store))
    }
    var body: some View {
        NativeNavigation {
            VStack(spacing: 0) {
                ZStack {
                    EPUBCanvas(reading: reading)
                    if let error = reading.error { RecoveryCard(message: error) { reading.open() }.padding().background(appearance.background) }
                    else if !reading.ready { ProgressView(l10n("Opening {0}…", reading.source.ebook.format.uppercased())).padding().background(appearance.background) }
                }
                if !reading.status.isEmpty { Text(reading.status).font(.caption).padding(.vertical, 4).accessibilityIdentifier("reader-position") }
                if let warning = reading.locationWarning { Text(warning).font(.caption).padding(.horizontal).accessibilityIdentifier("reading-location-warning") }
                if player.session != nil { ReaderAudioControls() }
                if let error = store.error ?? reading.savingError {
                    Text(error).font(.caption).foregroundColor(.red).padding(.horizontal).accessibilityIdentifier("reading-save-error")
                } else if store.waitingForListening {
                    Text(l10n("Passage saved on this device. Sync follows when listening closes.")).font(.caption).foregroundColor(ShelfStyle.secondaryText).padding(.horizontal)
                }
            }.background(appearance.background).navigationTitle(reading.source.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) { Button(l10n("Close reader")) { presentation.wrappedValue.dismiss() } }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if !reading.isComic {
                            Button { searching = true } label: { Image(systemName: "magnifyingglass") }.accessibilityLabel(l10n("Search")).disabled(!reading.ready)
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { contents = true } label: { Image(systemName: "list.bullet") }.accessibilityLabel(l10n("Contents")).disabled(!reading.ready)
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { settings = true } label: { Image(systemName: "textformat.size") }.accessibilityLabel(l10n("Reading settings")).disabled(!reading.ready)
                    }
                    ToolbarItem(placement: .bottomBar) {
                        Button { reading.call("turn", false) } label: { Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44) }
                            .accessibilityLabel(l10n("Previous page")).disabled(!reading.ready)
                    }
                    ToolbarItem(placement: .bottomBar) {
                        Button { reading.call("turn", true) } label: { Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44) }
                            .accessibilityLabel(l10n("Next page")).disabled(!reading.ready)
                    }
                }
                .sheet(isPresented: $contents) {
                    NativeNavigation { ShelfList {
                        ForEach(reading.chapters) { chapter in Button(chapter.title) { reading.call("navigate", chapter.href); contents = false } }
                        if !reading.details.isEmpty {
                            Section(header: Text(l10n("Details"))) { ForEach(reading.details) { detail in HStack { Text(detail.title); Spacer(); Text(detail.value).foregroundColor(ShelfStyle.secondaryText) } } }
                        }
                    }.navigationTitle(l10n("Contents")).toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { contents = false } } } }.listeningSheet()
                }
                .sheet(isPresented: $searching) {
                    NativeNavigation {
                        ShelfList {
                            TextField(l10n("Search"), text: $query).accessibilityIdentifier("reader-search-query")
                            Button(l10n("Search")) { reading.call("searchBook", query) }.disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            ForEach(reading.results) { result in Button(result.title) { reading.call("navigate", result.href); searching = false } }
                        }.navigationTitle(l10n("Search")).toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { searching = false } } }
                    }.listeningSheet()
                }
                .sheet(isPresented: $settings) {
                    NativeNavigation {
                        ShelfForm {
                            EPUBPreferenceSections(comic: reading.isComic)
                        }.navigationTitle(l10n("Reading settings")).toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { settings = false } } }
                    }.listeningSheet()
                }
        }.accentColor(ShelfStyle.accent)
            .onAppear { reading.context(listening: player.session != nil || player.preparing, active: scenePhase == .active && !contents && !settings && !searching) }
            .onChange(of: player.session?.id) { _ in reading.context(listening: player.session != nil || player.preparing, active: scenePhase == .active && !contents && !settings && !searching) }
            .onChange(of: player.preparing) { _ in reading.context(listening: player.session != nil || player.preparing, active: scenePhase == .active && !contents && !settings && !searching) }
            .onChange(of: scenePhase) { phase in reading.context(listening: player.session != nil || player.preparing, active: phase == .active && !contents && !settings && !searching) }
            .onChange(of: contents) { _ in reading.context(listening: player.session != nil || player.preparing, active: scenePhase == .active && !contents && !settings && !searching) }
            .onChange(of: settings) { _ in reading.context(listening: player.session != nil || player.preparing, active: scenePhase == .active && !contents && !settings && !searching) }
            .onChange(of: searching) { _ in reading.context(listening: player.session != nil || player.preparing, active: scenePhase == .active && !contents && !settings && !searching) }
            .onDisappear { reading.detach() }
    }
}

struct EbookReader: View {
    let source: ReadingSource
    let api: APIClient
    let store: ReadingStore
    var body: some View {
        Group {
            if source.ebook.format == "pdf" { PDFReader(source: source, api: api, store: store) }
            else { EPUBReader(source: source, api: api, store: store) }
        }.nativeLocalization()
    }
}

// One persisted value is shared by Settings and every reader; the bridge never writes a stale reader copy.
@MainActor private final class EPUBPreferenceStore: ObservableObject {
    static let shared = EPUBPreferenceStore()
    private static let key = "previewEPUBPreferences"
    @Published var value: EPUBPreferences {
        didSet { if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: Self.key) } }
    }
    private let defaults: UserDefaults
    private var defaultsChanges: AnyCancellable?
    private static func read(_ defaults: UserDefaults) -> EPUBPreferences {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(EPUBPreferences.self, from: $0) } ?? EPUBPreferences()
    }
    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        value = Self.read(defaults)
        defaultsChanges = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: RunLoop.main).sink { [weak self] _ in
                guard let self else { return }
                let latest = Self.read(self.defaults)
                if latest != self.value { self.value = latest }
            }
    }
}

private struct EPUBPreferenceSections: View {
    /// Shows only what applies to comics when true and only what applies to text when false; nil shows everything.
    var comic: Bool?
    @ObservedObject private var preferences = EPUBPreferenceStore.shared
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        Group {
            Section(header: Text(l10n("Navigation"))) {
                Picker(l10n("Volume buttons"), selection: $preferences.value.volume) {
                    Text(l10n("Enabled")).tag("enabled"); Text(l10n("Mirrored")).tag("mirrored"); Text(l10n("Off")).tag("none")
                }.accessibilityIdentifier("reader-volume-mode")
                Toggle(l10n("While listening"), isOn: $preferences.value.volumeWhileListening)
                    .accessibilityLabel(l10n("Use volume buttons to navigate during playback"))
            }
            Section(header: Text(l10n("Display"))) {
                Toggle(l10n("Keep screen awake"), isOn: $preferences.value.keepAwake)
                Picker(l10n("Theme"), selection: $preferences.value.theme) { Text(l10n("Light", context: .theme)).tag("light"); Text(l10n("Dark", context: .theme)).tag("dark"); Text(l10n("Black", context: .theme)).tag("black") }.accessibilityIdentifier("reader-theme")
                if comic != false {
                    Picker(l10n("Page fit"), selection: Binding(get: { preferences.value.fit ?? "page" }, set: { preferences.value.fit = $0 })) {
                        Text(l10n("Fit page")).tag("page"); Text(l10n("Fit width")).tag("width")
                    }
                }
                if comic != true {
                Picker(l10n("Font"), selection: $preferences.value.font) { Text(l10n("Serif")).tag("serif"); Text(l10n("Sans serif")).tag("sans-serif"); Text(l10n("Monospace")).tag("monospace") }
                Picker(l10n("Spread"), selection: $preferences.value.spread) { Text(l10n("Automatic")).tag("auto"); Text(l10n("Single page")).tag("none"); Text(l10n("Two pages")).tag("always") }
                }
            }
            if comic != true { Section(header: Text(l10n("Typography"))) {
                Text(l10n("Font size {0}%", Int(preferences.value.scale)))
                Slider(value: $preferences.value.scale, in: 5...300, step: 5).accessibilityLabel(l10n("Font size"))
                Text(l10n("Line spacing {0}%", Int(preferences.value.spacing)))
                Slider(value: $preferences.value.spacing, in: 100...300, step: 5).accessibilityLabel(l10n("Line spacing"))
                Text(l10n("Text weight {0}", Int(preferences.value.stroke)))
                Slider(value: $preferences.value.stroke, in: 0...300, step: 5).accessibilityLabel(l10n("Text weight"))
            } }
        }
    }
}

struct NativeReadingSettings: View {
    @AppStorage("previewPDFContinuous") private var continuous = false
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        ShelfForm {
            EPUBPreferenceSections()
            Section(header: Text("PDF")) { Toggle(l10n("Continuous scrolling"), isOn: $continuous) }
        }.navigationTitle(l10n("Reading preferences")).navigationBarTitleDisplayMode(.inline)
    }
}
