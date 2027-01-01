import SwiftUI

struct ReaderChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    var level = 0
    /// Where it starts in the book, or nil for an entry that leads nowhere.
    let start: Double?
    var label: String? = nil
}

/// What the strips around a page show. Every reader fills this in; the stage draws it.
struct ReaderPlace: Equatable {
    var fraction = 0.0
    var chapter = ""
    /// The position beside the scrubber, such as a percentage or "Page 3 of 20".
    var position = ""
    /// What the strip under a page says while the controls are away.
    var footnote = ""
    var atStart = true
    var atEnd = false
    var rightToLeft = false
    /// Where the reader was before a jump, while going back is on offer.
    var back: String?
}

/// The frame every reader shares: a page between two strips of a fixed height. The strips hold the controls or, while
/// reading, the chapter and position, so showing the controls never covers or moves the text.
struct ReaderStage<Canvas: View, Tools: View>: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var player: ApplePlayback
    @ObservedObject var store: ReadingStore
    let title: String
    let palette: ReaderPalette
    @Binding var controls: Bool
    let ready: Bool
    let opening: String
    let error: String?
    let retry: () -> Void
    let place: ReaderPlace
    var warning: String?
    var savingError: String?
    let turn: (Bool) -> Void
    let seek: (Double) -> Void
    /// Names the spot under the scrubber while it moves.
    let preview: (Double) -> String
    var goBack: () -> Void = {}
    @ViewBuilder let tools: Tools
    @ViewBuilder let canvas: Canvas
    @State private var scrubbing: Double?
    @State private var dragging = false

    private var showing: Bool { controls || !ready || UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning }
    private var large: Bool { sizeCategory.isAccessibilityCategory }

    var body: some View {
        GeometryReader { safe in
            GeometryReader { display in
                let edges = StageEdges(display, insets: safe.safeAreaInsets)
                VStack(spacing: 0) {
                    header(edges).padding(.leading, edges.headerLeading).padding(.trailing, edges.headerTrailing).padding(.top, edges.header)
                    ZStack {
                        canvas
                        if let error {
                            RecoveryCard(title: l10n("Couldn't open this book"), symbol: "book.closed", message: error, retry: retry).padding().frame(maxWidth: 560, maxHeight: .infinity).frame(maxWidth: .infinity).background(palette.pageColor)
                        } else if !ready {
                            ProgressView(opening).foregroundColor(palette.secondaryColor).frame(maxWidth: .infinity, maxHeight: .infinity).background(palette.pageColor)
                        }
                    }.overlay(bubble, alignment: .bottom).padding(.leading, edges.leading).padding(.trailing, edges.trailing)
                    Group { notices; footer }.padding(.leading, edges.footerLeading).padding(.trailing, edges.footerTrailing)
                    if player.session != nil { ReaderAudioControls().padding(.leading, edges.insets.leading).padding(.trailing, edges.insets.trailing) }
                }.padding(.bottom, edges.footer)
            }.background(palette.pageColor).ignoresSafeArea(.container)
        }.readerTint(palette)
            .ignoresSafeArea(.keyboard)
            .statusBar(hidden: true)
            .modifier(QuietSystemOverlays(quiet: !showing))
            .preferredColorScheme(palette.dark ? .dark : .light)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: showing)
    }

    private func header(_ edges: StageEdges) -> some View {
        ZStack {
            if !showing {
                Text(place.chapter.isEmpty ? title : place.chapter).font(.caption).foregroundColor(palette.secondaryColor).lineLimit(1)
                    .padding(.horizontal, 24).padding(.leading, max(0, edges.headerTrailing - edges.headerLeading)).padding(.trailing, max(0, edges.headerLeading - edges.headerTrailing))
                    .frame(maxWidth: .infinity).contentShape(Rectangle()).onTapGesture { controls = true }
            }
            StripControls(shown: showing) { HStack(spacing: 0) {
                Button { presentation.wrappedValue.dismiss() } label: { ReaderSymbol("xmark") }.accessibilityLabel(l10n("Close reader")).keyboardShortcut(.cancelAction)
                Group {
                    if let back = place.back {
                        Button(action: goBack) {
                            Label(l10n("Back to {0}", back), systemImage: "arrow.uturn.backward").font(.subheadline.weight(.medium)).foregroundColor(palette.accentColor)
                                .lineLimit(1).frame(minHeight: 44).contentShape(Rectangle())
                        }.accessibilityIdentifier("reader-back")
                    } else {
                        Text(title).font(.subheadline.weight(.semibold)).foregroundColor(palette.textColor).lineLimit(1).accessibilityAddTraits(.isHeader)
                    }
                }.padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                tools.disabled(!ready)
            }.padding(.horizontal, 8) }
        }.frame(minHeight: 48).readerStripText().background(Group { if !showing { shortcuts } })
    }

    private var footer: some View {
        ZStack {
            if !showing {
                HStack {
                    Text(place.footnote)
                    Spacer(minLength: 12)
                    Text(place.footnote == place.position ? "" : place.position)
                }.font(.caption.monospacedDigit()).foregroundColor(palette.secondaryColor).lineLimit(1).padding(.horizontal, 24)
                    .contentShape(Rectangle()).onTapGesture { controls = true }
            }
            StripControls(shown: showing) { Group {
                if large { VStack(spacing: 0) { HStack { previous; Spacer(); position; Spacer(); next }; scrubber } }
                else { HStack(spacing: 8) { previous; scrubber; position; next } }
            }.padding(.horizontal, 8).environment(\.layoutDirection, place.rightToLeft ? .rightToLeft : .leftToRight) }
        }.frame(minHeight: 48).readerStripText()
    }
    private var previous: some View {
        Button { turn(false) } label: { ReaderSymbol("chevron.backward") }.accessibilityLabel(l10n("Previous page")).disabled(!ready || place.atStart)
            .keyboardShortcut(backKey, modifiers: [])
    }
    private var next: some View {
        Button { turn(true) } label: { ReaderSymbol("chevron.forward") }.accessibilityLabel(l10n("Next page")).disabled(!ready || place.atEnd)
            .keyboardShortcut(onKey, modifiers: [])
    }
    private var backKey: KeyEquivalent { place.rightToLeft ? .rightArrow : .leftArrow }
    private var onKey: KeyEquivalent { place.rightToLeft ? .leftArrow : .rightArrow }
    /// Stands in for the keys of the controls while those are away.
    private var shortcuts: some View {
        Group {
            Button("") { presentation.wrappedValue.dismiss() }.keyboardShortcut(.cancelAction)
            Button("") { turn(false) }.keyboardShortcut(backKey, modifiers: []).disabled(!ready || place.atStart)
            Button("") { turn(true) }.keyboardShortcut(onKey, modifiers: []).disabled(!ready || place.atEnd)
        }.frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
    private var position: some View {
        Text(place.position).font(.caption.monospacedDigit()).foregroundColor(palette.secondaryColor).lineLimit(1).fixedSize()
            .accessibilityIdentifier("reader-position")
    }
    private var scrubber: some View {
        Slider(value: Binding(get: { scrubbing ?? place.fraction }, set: { value in
            if dragging { scrubbing = value } else { seek(value) }
        }), in: 0...1) { editing in
            dragging = editing
            if !editing, let target = scrubbing { scrubbing = nil; seek(target) }
        }.disabled(!ready).accessibilityLabel(l10n("Position in book")).accessibilityValue(place.position).accessibilityIdentifier("reader-scrubber")
    }
    @ViewBuilder private var bubble: some View {
        if let scrubbing {
            Text(preview(scrubbing)).font(.footnote.weight(.medium)).foregroundColor(palette.textColor).multilineTextAlignment(.center).lineLimit(2)
                .modifier(ReaderBubble(palette: palette)).accessibilityHidden(true)
        }
    }
    @ViewBuilder private var notices: some View {
        if let warning {
            Text(warning).font(.caption).foregroundColor(palette.secondaryColor).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20).padding(.vertical, 4).accessibilityIdentifier("reading-location-warning")
        }
        if let failure = store.error ?? savingError {
            Label(failure, systemImage: "exclamationmark.triangle").font(.caption).foregroundColor(palette.textColor).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20).padding(.vertical, 4).accessibilityElement(children: .combine).accessibilityIdentifier("reading-save-error")
        } else if store.waitingForListening {
            Text(l10n("Your place is saved on this device. It syncs when listening stops.")).font(.caption).foregroundColor(palette.secondaryColor)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 20).padding(.vertical, 4)
        }
    }
}

/// A camera in a corner of the display fits beside the controls in the strip above the page, which leaves the page the
/// full width. Anywhere else the system's own margins apply.
@MainActor private struct StageEdges {
    let insets: EdgeInsets
    private(set) var leading: CGFloat
    private(set) var trailing: CGFloat
    private(set) var header: CGFloat
    private(set) var footer: CGFloat
    /// Whether the camera is beside the strip under the page rather than the one above it.
    private(set) var footerInset = false
    init(_ display: GeometryProxy, insets: EdgeInsets) {
        self.insets = insets
        leading = insets.leading; trailing = insets.trailing; header = insets.top; footer = insets.bottom
        #if ABS_SDK_27_1
        guard #available(iOS 27.1, *), leading + trailing > 0 else { return }
        // The status area around the camera comes and goes with the status bar; the camera itself stays.
        guard let camera = display.reservedRegions(kind: .occlusion).map(\.frame).min(by: { $0.width * $0.height < $1.width * $1.height }) else { return }
        if camera.maxY < display.size.height * 0.2 {
            leading = 0; trailing = 0; header = max(insets.top, camera.midY - 24)
        } else if camera.minY > display.size.height * 0.8 {
            leading = 0; trailing = 0; footer = max(insets.bottom, display.size.height - camera.midY - 24); footerInset = true
        }
        #endif
    }
}

private extension StageEdges {
    var headerLeading: CGFloat { footerInset ? 0 : insets.leading }
    var headerTrailing: CGFloat { footerInset ? 0 : insets.trailing }
    var footerLeading: CGFloat { footerInset ? insets.leading : leading }
    var footerTrailing: CGFloat { footerInset ? insets.trailing : trailing }
}

/// Controls that leave the screen for real while they are away, yet keep their strip's height, so the page never moves.
private struct StripControls<Content: View>: View {
    let shown: Bool
    @ViewBuilder let content: Content
    var body: some View {
        if shown { content.transition(.opacity) } else { content.hidden() }
    }
}

struct ReaderSymbol: View {
    let name: String
    init(_ name: String) { self.name = name }
    var body: some View { Image(systemName: name).font(.system(size: 18, weight: .medium)).frame(width: 44, height: 44).contentShape(Rectangle()).accessibilityHidden(true) }
}

private struct ReaderBubble: ViewModifier {
    let palette: ReaderPalette
    func body(content: Content) -> some View {
        content.padding(.horizontal, 16).padding(.vertical, 10).background(palette.pageColor).clipShape(Capsule())
            .overlay(Capsule().strokeBorder(palette.secondaryColor.opacity(0.35))).shadow(color: Color.black.opacity(0.18), radius: 10, y: 3)
            .padding(.horizontal, 20).padding(.bottom, 8)
    }
}

private struct QuietSystemOverlays: ViewModifier {
    let quiet: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16, *) { content.persistentSystemOverlays(quiet ? .hidden : .automatic) } else { content }
    }
}

extension View {
    /// The strips are as tall as a bar and, like the system's bars, hold text only up to a size that fits them.
    @ViewBuilder fileprivate func readerStripText() -> some View {
        if #available(iOS 15, *) { dynamicTypeSize(...DynamicTypeSize.xxxLarge) } else { self }
    }
    /// Settings open over half the page, so a change shows on the text behind them.
    @ViewBuilder func readerSettingsSheet() -> some View {
        if #available(iOS 16.4, *) {
            presentationDetents([.medium, .large]).presentationDragIndicator(.visible).presentationBackgroundInteraction(.enabled(upThrough: .medium))
        } else if #available(iOS 16, *) {
            presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        } else { self }
    }
}

/// A sheet over the page keeps to light or dark with it, whatever the rest of the app uses.
private struct ReaderSheetColors: ViewModifier {
    @Environment(\.shelfAppearance) private var appearance
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    func body(content: Content) -> some View {
        let palette = preferences.value.readerTheme.palette(appearance)
        content.readerTint(palette).preferredColorScheme(palette.dark ? .dark : .light)
    }
}
extension View {
    @ViewBuilder func readerTint(_ palette: ReaderPalette) -> some View {
        if #available(iOS 15, *) { tint(palette.accentColor).accentColor(palette.accentColor) } else { accentColor(palette.accentColor) }
    }
    func readerSheetColors() -> some View { modifier(ReaderSheetColors()) }
}

struct ReaderSettingsSheet<Extra: View>: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    let title: String
    let content: ReaderContent
    @ViewBuilder let extra: Extra
    var body: some View {
        NativeNavigation {
            ShelfForm { extra; ReaderPreferenceSections(content: content) }.toggleStyle(SwitchToggleStyle(tint: ShelfStyle.accent))
                .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { presentation.wrappedValue.dismiss() } } }
        }.statusBar(hidden: true).readerSettingsSheet().readerSheetColors()
    }
}

/// What a comic says about itself.
struct ReaderDetail: Identifiable { let id: Int; let title: String; let value: String }

struct ReaderContentsSheet<Pages: View>: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    let chapters: [ReaderChapter]
    let current: Int?
    var details: [ReaderDetail] = []
    let pick: (ReaderChapter) -> Void
    /// Thumbnails, where a document has pages to picture.
    let pages: Pages?
    @State private var thumbnails: Bool
    init(chapters: [ReaderChapter], current: Int?, details: [ReaderDetail] = [], pages: Pages?, pick: @escaping (ReaderChapter) -> Void) {
        self.chapters = chapters; self.current = current; self.details = details; self.pages = pages; self.pick = pick
        _thumbnails = State(initialValue: chapters.isEmpty)
    }
    var body: some View {
        NativeNavigation {
            Group {
                if let pages, thumbnails || chapters.isEmpty && details.isEmpty { pages } else { list }
            }.navigationTitle(l10n("Contents")).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { presentation.wrappedValue.dismiss() } }
                    ToolbarItem(placement: .principal) {
                        if pages != nil, !chapters.isEmpty || !details.isEmpty {
                            Picker(l10n("Contents"), selection: $thumbnails) { Text(l10n(chapters.isEmpty ? "Details" : "Contents")).tag(false); Text(l10n("Pages")).tag(true) }
                                .pickerStyle(SegmentedPickerStyle()).fixedSize()
                        }
                    }
                }
        }.listeningSheet().readerSheetColors()
    }
    private var list: some View {
        ScrollViewReader { scroll in
            ShelfList {
                if chapters.isEmpty, pages == nil { Text(l10n("This book has no table of contents.")).foregroundColor(ShelfStyle.secondaryText) }
                ForEach(chapters) { chapter in
                    let here = chapter.id == current
                    Button { pick(chapter); presentation.wrappedValue.dismiss() } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(chapter.title).font(here ? .body.weight(.semibold) : chapter.level == 0 ? .body : .callout)
                                .foregroundColor(here ? ShelfStyle.accent : .primary).multilineTextAlignment(.leading)
                            Spacer(minLength: 8)
                            if let label = chapter.label ?? chapter.start.map(ReaderText.percent) {
                                Text(label).font(.callout.monospacedDigit()).foregroundColor(ShelfStyle.secondaryText)
                            }
                        }.padding(.leading, CGFloat(min(chapter.level, 4)) * 16).contentShape(Rectangle())
                    }.disabled(chapter.start == nil).id(chapter.id)
                        .accessibilityLabel(chapter.title).accessibilityAddTraits(here ? .isSelected : [])
                }
                if !details.isEmpty {
                    Section(header: Text(l10n("Details"))) {
                        ForEach(details) { detail in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(detail.title).font(.caption).foregroundColor(ShelfStyle.secondaryText); Text(detail.value)
                            }.accessibilityElement(children: .combine)
                        }
                    }
                }
            }.onAppear { if let current { scroll.scrollTo(current, anchor: .center) } }
        }
    }
}
extension ReaderContentsSheet where Pages == EmptyView {
    init(chapters: [ReaderChapter], current: Int?, details: [ReaderDetail] = [], pick: @escaping (ReaderChapter) -> Void) {
        self.init(chapters: chapters, current: current, details: details, pages: nil, pick: pick)
    }
}

struct ReaderMatch: Identifiable {
    let id: Int
    let heading: String
    let before: String
    let match: String
    let after: String
}

/// Searches as the reader types and keeps the results for the next time it opens.
struct ReaderSearchSheet: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    @Binding var query: String
    let results: [ReaderMatch]
    let searching: Bool
    let searched: String
    let search: (String) -> Void
    let pick: (ReaderMatch) -> Void
    @State private var pending: Task<Void, Never>?
    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var groups: [(heading: String, matches: [ReaderMatch])] {
        results.reduce(into: []) { groups, match in
            if groups.last?.heading == match.heading { groups[groups.count - 1].matches.append(match) } else { groups.append((match.heading, [match])) }
        }
    }
    var body: some View {
        NativeNavigation {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(ShelfStyle.secondaryText).accessibilityHidden(true)
                    TextField(l10n("Search this book"), text: $query, onCommit: { run(now: true) })
                        .disableAutocorrection(true).autocapitalization(.none).accessibilityIdentifier("reader-search-query")
                    if searching { ProgressView().accessibilityLabel(l10n("Searching…")) }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(ShelfStyle.secondaryText).frame(minWidth: 32, minHeight: 32) }
                            .accessibilityLabel(l10n("Clear search"))
                    }
                }.padding(.horizontal, 12).frame(minHeight: 44).background(Color(UIColor.tertiarySystemFill)).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, 20).padding(.vertical, 8)
                list
            }.navigationTitle(l10n("Search")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { presentation.wrappedValue.dismiss() } } }
        }.listeningSheet().readerSheetColors().onChange(of: query) { _ in run(now: false) }
    }
    private var list: some View {
        ShelfList {
            if results.isEmpty, !searching, !searched.isEmpty, searched == trimmed {
                Text(l10n("Nothing in this book matches “{0}”.", searched)).foregroundColor(ShelfStyle.secondaryText)
            }
            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                Section(header: Text(group.heading)) {
                    ForEach(group.matches) { match in
                        Button { pick(match); presentation.wrappedValue.dismiss() } label: {
                            (Text(match.before).foregroundColor(ShelfStyle.secondaryText) + Text(match.match).bold().foregroundColor(.primary) + Text(match.after).foregroundColor(ShelfStyle.secondaryText))
                                .font(.callout).lineLimit(3).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.accessibilityIdentifier("reader-result-\(match.id)")
                    }
                }
            }
        }
    }
    private func run(now: Bool) {
        pending?.cancel()
        let text = trimmed
        guard text != searched || text.isEmpty else { return }
        pending = Task {
            if !now { try? await Task.sleep(nanoseconds: 350_000_000) }
            if !Task.isCancelled { search(text) }
        }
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
