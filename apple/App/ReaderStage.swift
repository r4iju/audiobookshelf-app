import SwiftUI

struct ReaderChapter: Identifiable, Equatable {
    let id: Int
    let title: String
    var level = 0
    /// Where it starts in the book, or nil for an entry that leads nowhere.
    let start: Double?
    var label: String? = nil
}

struct ReaderPlace: Equatable {
    var fraction = 0.0
    var chapter = ""
    /// The position beside the scrubber, such as a percentage or "Page 3 of 20".
    var position = ""
    /// How much of the chapter is left, where that is known.
    var footnote = ""
    /// What stands under the page while reading, where the page does not print its own number.
    var pageLabel = ""
    var atStart = true
    var atEnd = false
    var rightToLeft = false
    /// Where the reader was before a jump, while going back is on offer.
    var back: String?
}

/// One entry of the reader's menu.
struct ReaderTool: Identifiable {
    let title: String
    let symbol: String
    var detail = ""
    let action: () -> Void
    var id: String { title }
}

/// What the scrubber stands on while it moves.
struct ReaderSpot { let title: String; let detail: String }

/// Where things go on a display: the page, what its text keeps clear of, and where controls can be touched.
@MainActor struct StageFrame: Equatable {
    /// The page reaches every edge of the display, except on a phone propped up half folded, where it ends at the fold.
    private(set) var page: CGSize
    private(set) var text = EdgeInsets()
    private(set) var picture = EdgeInsets()
    /// Around the close button, and around the controls at the bottom.
    private(set) var head = EdgeInsets()
    private(set) var bar = EdgeInsets()
    /// A bookmark's ribbon hangs from the top edge, beside a camera in the corner.
    private(set) var ribbon = EdgeInsets()
    /// The half of a propped-up phone that lies on the table and holds the controls.
    private(set) var deck: CGRect?

    init(_ display: GeometryProxy, insets: EdgeInsets) {
        let size = display.size, short = size.height < 500
        page = size
        var sides = (leading: insets.leading, trailing: insets.trailing)
        head = EdgeInsets(top: max(10, insets.top - 46), leading: insets.leading + 16, bottom: 0, trailing: insets.trailing + 16)
        bar = EdgeInsets(top: 0, leading: insets.leading + 16, bottom: max(12, insets.bottom - 12), trailing: insets.trailing + 16)
        text.top = short ? max(24, insets.top + 8) : max(60, insets.top + 14)
        text.bottom = short ? max(36, insets.bottom + 12) : max(52, insets.bottom + 26)
        #if ABS_SDK_27_1
        if #available(iOS 27.1, *) {
            // The status area around the camera comes and goes with the status bar; the camera itself stays. Beside a
            // corner camera the page can use the full width, since the margins above and below it are taller than it is.
            if insets.leading + insets.trailing > 0, let camera = display.reservedRegions(kind: .occlusion).map(\.frame).min(by: { $0.width * $0.height < $1.width * $1.height }) {
                if camera.maxY < size.height * 0.2 {
                    sides = (0, 0); head.top = max(insets.top, camera.midY - 22); bar.leading = 16; bar.trailing = 16; text.top = max(text.top, camera.maxY + 10)
                    let clear = min(camera.maxX, size.width - camera.minX) + 10
                    if insets.trailing > insets.leading { ribbon.trailing = clear } else { ribbon.leading = clear }
                } else if camera.minY > size.height * 0.8 {
                    sides = (0, 0); bar.bottom = max(insets.bottom, size.height - camera.midY - 22); head.leading = 16; head.trailing = 16; text.bottom = max(text.bottom, size.height - camera.minY + 10)
                }
            }
            if let fold = display.reservedRegions(kind: .division).map(\.frame).first, fold.width > fold.height, fold.minY > 200, size.height - fold.maxY > 180 {
                page.height = fold.midY; text.bottom = max(36, fold.height / 2 + 22)
                deck = CGRect(x: 0, y: fold.maxY, width: size.width, height: size.height - fold.maxY)
            }
        }
        #endif
        // Two facing pages meet in the middle of the display, which on a folding phone is the fold.
        if size.width > size.height { let most = max(sides.leading, sides.trailing); sides = (most, most) }
        text.leading = sides.leading; text.trailing = sides.trailing
        picture = EdgeInsets(top: short ? insets.top : max(insets.top, text.top - 44), leading: sides.leading, bottom: short ? insets.bottom : max(insets.bottom, 28), trailing: sides.trailing)
        if deck != nil { picture.bottom = text.bottom }
    }
}

/// The frame every reader shares: a page that fills the display and controls that float over it, so showing them never
/// moves the text.
struct ReaderStage<Canvas: View>: View {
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
    let preview: (Double) -> ReaderSpot
    var goBack: () -> Void = {}
    /// Whether the page on show is bookmarked, and the button that changes that.
    let bookmarked: Bool
    let bookmark: () -> Void
    /// Draws the ribbon here, for a page that cannot carry its own.
    var ribbon = true
    let tools: [ReaderTool]
    @ViewBuilder let canvas: (StageFrame) -> Canvas
    @State private var scrubbing: Double?
    @State private var dragging = false
    @State private var menu = false
    @State private var slow = false

    private var showing: Bool { controls || !ready || UIAccessibility.isVoiceOverRunning }
    private var large: Bool { sizeCategory.isAccessibilityCategory }
    private var failure: String? { store.error ?? savingError }
    private var motion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.2) }

    var body: some View {
        GeometryReader { safe in
            GeometryReader { display in
                let frame = StageFrame(display, insets: safe.safeAreaInsets)
                ZStack(alignment: .topLeading) {
                    page(frame).frame(width: frame.page.width, height: frame.page.height)
                    if let deck = frame.deck {
                        self.deck(frame).frame(width: deck.width, height: deck.height).offset(x: deck.minX, y: deck.minY)
                    } else { floating(frame) }
                }
            }.background(palette.pageColor).ignoresSafeArea()
        }.readerTint(palette)
            .ignoresSafeArea(.keyboard)
            .statusBar(hidden: true)
            .modifier(QuietSystemOverlays(quiet: !showing))
            .preferredColorScheme(palette.dark ? .dark : .light)
            .onChange(of: failure) { if $0 != nil { controls = true } }
            .onChange(of: showing) { if !$0 { menu = false } }
            .background(shortcuts)
    }

    private func page(_ frame: StageFrame) -> some View {
        ZStack {
            canvas(frame)
            if let error {
                RecoveryCard(title: l10n("Couldn't open this book"), symbol: "book.closed", message: error, retry: retry).padding().frame(maxWidth: 560, maxHeight: .infinity).frame(maxWidth: .infinity).background(palette.pageColor)
            } else if !ready {
                // Most books open before a spinner would do more than flash.
                ZStack { if slow { ProgressView(opening).foregroundColor(palette.secondaryColor).transition(.opacity) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(palette.pageColor)
                    .onAppear { slow = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { withAnimation { slow = true } } }
            } else {
                if ribbon, bookmarked, !showing {
                    ReaderRibbon().frame(height: max(24, min(54, frame.text.top - 8))).padding(.trailing, max(frame.ribbon.trailing, frame.text.trailing + 22))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).transition(.opacity)
                }
                turners
            }
        }
    }

    /// The margins turn the page when they are touched; these name them for assistive technology.
    private var turners: some View {
        HStack {
            turner(place.rightToLeft)
            Spacer()
            if !showing {
                Color.clear.frame(width: 120).frame(maxHeight: 260).accessibilityElement().accessibilityLabel(l10n("Reading menu"))
                    .accessibilityAddTraits(.isButton).accessibilityAction { controls = true }
                Spacer()
            }
            turner(!place.rightToLeft)
        }.environment(\.layoutDirection, .leftToRight).allowsHitTesting(false)
    }
    private func turner(_ forward: Bool) -> some View {
        Color.clear.frame(width: 44).frame(maxHeight: 260).accessibilityElement().accessibilityLabel(l10n(forward ? "Next page" : "Previous page"))
            .accessibilityAddTraits(.isButton).accessibilityAction { controls = false; turn(forward) }.disabled(forward ? place.atEnd : place.atStart)
    }

    // MARK: Floating controls

    private func floating(_ frame: StageFrame) -> some View {
        ZStack {
            if !showing, !place.pageLabel.isEmpty {
                Text(place.pageLabel).font(.caption.monospacedDigit()).foregroundColor(palette.secondaryColor).lineLimit(1).readerBarText()
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, max(6, frame.bar.bottom - 14)).allowsHitTesting(false)
            }
            if showing {
                if menu { Color.black.opacity(0.001).onTapGesture { withAnimation(motion) { menu = false } }.accessibilityHidden(true) }
                HStack(spacing: 10) { bookmarkButton; close }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, frame.head.top).padding(.leading, frame.head.leading).padding(.trailing, frame.head.trailing).transition(.opacity)
                VStack(spacing: 10) {
                    Spacer(minLength: frame.head.top + 54)
                    if scrubbing != nil { bubble } else { notices }
                    if player.session != nil, !menu { ReaderAudioControls().readerGlass(palette) }
                    HStack(alignment: .bottom, spacing: 10) {
                        if !menu { backPill.transition(.opacity) }
                        Spacer(minLength: 0)
                        if menu { menuList.transition(.scale(scale: 0.86, anchor: .bottomTrailing).combined(with: .opacity)) }
                    }
                    HStack(spacing: 10) { scrubber; menuButton }
                }.frame(maxWidth: 680).frame(maxWidth: .infinity)
                    .padding(.bottom, frame.bar.bottom).padding(.leading, frame.bar.leading).padding(.trailing, frame.bar.trailing)
                    .readerBarText().transition(.opacity)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).animation(motion, value: showing)
    }
    private var bookmarkButton: some View {
        Button(action: bookmark) { ReaderSymbol(bookmarked ? "bookmark.fill" : "bookmark").foregroundColor(bookmarked ? ReaderPalette.color(HighlightColor.underline.ink(dark: palette.dark)) : .primary) }
            .readerGlass(palette).disabled(!ready).accessibilityLabel(l10n(bookmarked ? "Remove bookmark" : "Bookmark this page")).accessibilityIdentifier("reader-bookmark")
    }
    private var close: some View {
        Button { presentation.wrappedValue.dismiss() } label: { ReaderSymbol("xmark") }.foregroundColor(.primary).readerGlass(palette).accessibilityLabel(l10n("Close reader"))
    }
    private var menuButton: some View {
        Button { withAnimation(motion) { menu.toggle() } } label: { ReaderSymbol(menu ? "chevron.down" : "list.bullet", size: 52) }.foregroundColor(.primary).readerGlass(palette)
            .disabled(!ready).accessibilityLabel(l10n("Reading menu")).accessibilityIdentifier("reader-menu")
    }
    private var menuList: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if !place.footnote.isEmpty { Text(place.footnote).font(.footnote).foregroundColor(palette.secondaryColor).padding(.horizontal, 16).frame(minHeight: 34).readerGlass(palette) }
            ForEach(tools) { tool in
                Button { withAnimation(motion) { menu = false }; tool.action() } label: {
                    HStack(spacing: 6) {
                        Text(tool.title).minimumScaleFactor(0.75)
                        if !tool.detail.isEmpty { Text("· " + tool.detail).foregroundColor(palette.secondaryColor).monospacedDigit().fixedSize() }
                        Spacer(minLength: 8)
                        Image(systemName: tool.symbol).font(.system(size: 18, weight: .medium)).frame(width: 28).accessibilityHidden(true)
                    }.foregroundColor(.primary).lineLimit(1).padding(.leading, 20).padding(.trailing, 14).frame(width: large ? 300 : 288).frame(minHeight: 50).contentShape(Rectangle())
                }.readerGlass(palette).accessibilityLabel(tool.title).accessibilityValue(tool.detail)
            }
        }
    }
    @ViewBuilder private var backPill: some View {
        if let back = place.back {
            Button(action: goBack) {
                Label(l10n("Back to {0}", back), systemImage: "arrow.uturn.backward").font(.subheadline.weight(.medium)).lineLimit(1).padding(.horizontal, 16).frame(minHeight: 44).contentShape(Rectangle())
            }.foregroundColor(.primary).readerGlass(palette).accessibilityIdentifier("reader-back")
        }
    }
    private var scrubber: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(place.chapter.isEmpty ? title : place.chapter).lineLimit(1)
                Spacer(minLength: 0)
                position
            }.font(.caption.weight(.medium)).foregroundColor(palette.secondaryColor)
            slider
        }.padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 2).readerGlass(palette)
    }
    private var position: some View {
        Text(place.position).monospacedDigit().lineLimit(1).fixedSize().accessibilityIdentifier("reader-position")
    }
    private var slider: some View {
        Slider(value: Binding(get: { scrubbing ?? place.fraction }, set: { value in
            if dragging { scrubbing = value } else { seek(value) }
        }), in: 0...1) { editing in
            dragging = editing
            if !editing, let target = scrubbing { scrubbing = nil; seek(target) }
        }.disabled(!ready).accessibilityLabel(l10n("Position in book")).accessibilityValue(place.position).accessibilityIdentifier("reader-scrubber")
            .environment(\.layoutDirection, place.rightToLeft ? .rightToLeft : .leftToRight)
    }
    @ViewBuilder private var bubble: some View {
        if let scrubbing {
            let spot = preview(scrubbing)
            VStack(spacing: 4) {
                if !spot.title.isEmpty { Text(spot.title).font(.headline).multilineTextAlignment(.center).lineLimit(2) }
                Text(spot.detail).font(.subheadline.monospacedDigit()).foregroundColor(palette.secondaryColor)
            }.padding(.horizontal, 24).padding(.vertical, 14).readerGlass(palette).accessibilityHidden(true)
        }
    }
    @ViewBuilder private var notices: some View {
        if let warning { notice(Text(warning)).accessibilityIdentifier("reading-location-warning") }
        if let failure {
            notice(Label(failure, systemImage: "exclamationmark.triangle")).accessibilityElement(children: .combine).accessibilityIdentifier("reading-save-error")
        } else if store.waitingForListening {
            notice(Text(l10n("Your place is saved on this device. It syncs when listening stops.")))
        }
    }
    private func notice<Content: View>(_ content: Content) -> some View {
        content.font(.footnote).foregroundColor(.primary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 18).padding(.vertical, 12).readerGlass(palette)
    }

    // MARK: Propped up

    /// The lower half of a phone standing on a table stays within reach, so its controls never leave.
    private func deck(_ frame: StageFrame) -> some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            if scrubbing != nil { bubble } else { notices }
            if player.session != nil { ReaderAudioControls() }
            VStack(spacing: 2) {
                Text(place.chapter.isEmpty ? title : place.chapter).font(.headline).lineLimit(1)
                position.font(.subheadline).foregroundColor(palette.secondaryColor)
            }
            slider
            HStack(spacing: 0) {
                deckButton("chevron.backward", l10n("Previous page")) { turn(false) }.disabled(!ready || place.atStart)
                ForEach(tools) { tool in Spacer(minLength: 4); deckButton(tool.symbol, tool.title, action: tool.action).disabled(!ready) }
                Spacer(minLength: 4)
                deckButton(bookmarked ? "bookmark.fill" : "bookmark", l10n(bookmarked ? "Remove bookmark" : "Bookmark this page"), action: bookmark).disabled(!ready)
                Spacer(minLength: 4)
                deckButton("xmark", l10n("Close reader")) { presentation.wrappedValue.dismiss() }
                Spacer(minLength: 4)
                deckButton("chevron.forward", l10n("Next page")) { turn(true) }.disabled(!ready || place.atEnd)
            }.environment(\.layoutDirection, place.rightToLeft ? .rightToLeft : .leftToRight)
            if let back = place.back { Button(l10n("Back to {0}", back), action: goBack).frame(minHeight: 44).accessibilityIdentifier("reader-back") }
            Spacer(minLength: 0)
        }.frame(maxWidth: 560).padding(.horizontal, 32).padding(.bottom, frame.bar.bottom).frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundColor(palette.textColor).readerBarText().background(Color.black.opacity(palette.dark ? 0.35 : 0.07))
    }
    private func deckButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { ReaderSymbol(symbol, size: 52) }.foregroundColor(.primary).readerGlass(palette).accessibilityLabel(label)
    }

    private var shortcuts: some View {
        Group {
            Button("") { presentation.wrappedValue.dismiss() }.keyboardShortcut(.cancelAction)
            Group {
                Button("") { turn(place.rightToLeft) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("") { turn(!place.rightToLeft) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("") { turn(true) }.keyboardShortcut(.space, modifiers: [])
                Button("") { turn(false) }.keyboardShortcut(.space, modifiers: .shift)
            }.disabled(!ready)
        }.frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct ReaderSymbol: View {
    let name: String
    var size: CGFloat = 44
    init(_ name: String, size: CGFloat = 44) { self.name = name; self.size = size }
    var body: some View { Image(systemName: name).font(.system(size: 18, weight: .medium)).frame(width: size, height: size).contentShape(Rectangle()).accessibilityHidden(true) }
}

private struct QuietSystemOverlays: ViewModifier {
    let quiet: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16, *) { content.persistentSystemOverlays(quiet ? .hidden : .automatic) } else { content }
    }
}

extension View {
    @ViewBuilder func readerTint(_ palette: ReaderPalette) -> some View {
        if #available(iOS 15, *) { tint(palette.accentColor).accentColor(palette.accentColor) } else { accentColor(palette.accentColor) }
    }
    func readerGlass(_ palette: ReaderPalette) -> some View {
        nativeFloatingControl(background: palette.controlColor, tint: palette.controlColor.opacity(0.8)).shadow(color: Color.black.opacity(palette.dark ? 0.4 : 0.12), radius: 12, y: 3)
    }
    /// Controls over a page, like the system's bars, hold text only up to a size that fits them.
    @ViewBuilder func readerBarText() -> some View {
        if #available(iOS 15, *) { dynamicTypeSize(...DynamicTypeSize.xxxLarge) } else { self }
    }
}

struct ReaderAudioControls: View {
    @EnvironmentObject private var player: ApplePlayback
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(player.title).font(.footnote.weight(.medium)).lineLimit(1)
                HStack(spacing: 4) {
                    PlaybackTime(player) { Text(String(Int(player.currentTime))).font(.caption.monospacedDigit()).accessibilityIdentifier("reader-audio-elapsed") }
                    Text(l10n("sec")).font(.caption)
                }.foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            playbackToggle(player, prefix: "reader-").frame(minWidth: 44, minHeight: 44)
            Button {
                Task { do { try await player.stop() } catch { player.error = ConnectionStore.recovery(for: error) } }
            } label: { Image(systemName: "stop.fill").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel(l10n("Stop listening"))
        }.buttonStyle(BorderlessButtonStyle()).padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 4)
    }
}
