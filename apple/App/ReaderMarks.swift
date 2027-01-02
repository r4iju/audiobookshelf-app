import SwiftUI
import Combine

enum HighlightColor: String, CaseIterable, Identifiable {
    case yellow, green, blue, pink, purple, underline
    var id: String { rawValue }
    var title: String {
        switch self {
        case .yellow: return NativeStrings.current("Yellow")
        case .green: return NativeStrings.current("Green")
        case .blue: return NativeStrings.current("Blue")
        case .pink: return NativeStrings.current("Pink")
        case .purple: return NativeStrings.current("Purple")
        case .underline: return NativeStrings.current("Underline")
        }
    }
    /// Behind the words: a pale wash on light paper and a deep one on dark, so the letters keep their contrast.
    func fill(dark: Bool) -> UInt32 {
        switch self {
        case .yellow: return dark ? 0x4f3f00 : 0xffe570
        case .green: return dark ? 0x1d4a17 : 0xbdeba0
        case .blue: return dark ? 0x123e68 : 0xb0d6ff
        case .pink: return dark ? 0x661c3b : 0xffb9d0
        case .purple: return dark ? 0x42286b : 0xd9c4fb
        case .underline: return dark ? 0x5c1c16 : 0xffc9c2
        }
    }
    /// For lines and the square of a note.
    func ink(dark: Bool) -> UInt32 {
        switch self {
        case .yellow: return dark ? 0xe8bd3a : 0xd99c00
        case .green: return dark ? 0x7cc95a : 0x4ea52b
        case .blue: return dark ? 0x6fb1f5 : 0x2f86e0
        case .pink: return dark ? 0xf07da4 : 0xe0457b
        case .purple: return dark ? 0xb88cf0 : 0x9056d6
        case .underline: return dark ? 0xff6b5e : 0xd8392b
        }
    }
    static func of(_ annotation: BookAnnotation) -> HighlightColor { HighlightColor(rawValue: annotation.color) ?? .yellow }
    /// A new highlight takes the colour of the one before it.
    static var latest: HighlightColor {
        get { UserDefaults.standard.string(forKey: "previewHighlightColor").flatMap(HighlightColor.init) ?? .yellow }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "previewHighlightColor") }
    }
}

/// The highlights, notes and bookmarks of the book that is open.
@MainActor final class ReaderMarks: ObservableObject {
    struct Passage { let location: String, text: String, chapter: String, fraction: Double; var over: [String] = [] }
    /// The highlight whose controls are up, and where it is on the page.
    struct Shown: Equatable { let id: String; let box: CGRect }
    struct Sharing: Identifiable { let id = UUID(); let text: String }
    @Published private(set) var all: [BookAnnotation] = []
    @Published var shown: Shown?
    @Published var editing: BookAnnotation?
    @Published var sharing: Sharing?
    let title: String
    private let book: AnnotationStore.Book
    private let store: AnnotationStore
    private let api: APIClient
    private var changes: AnyCancellable?
    /// Where each one stands in the book, once the reader has looked them all up.
    private var ranks: [String: Int] = [:]
    init(source: ReadingSource, api: APIClient, store: AnnotationStore) {
        title = source.title; self.api = api; self.store = store
        book = .init(account: source.account, itemID: source.itemID, format: source.ebook.format, file: source.fileID ?? "")
        refresh()
        changes = store.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.refresh() }
    }
    var error: String? { store.error ?? store.rejection(in: book) }
    var busy: Bool { editing != nil || sharing != nil }
    var highlights: [BookAnnotation] { all.filter { $0.kind == .highlight } }
    func open() { store.open(book, api: api) }
    func close() { store.close(book); changes = nil; shown = nil }

    private func refresh() {
        // Two devices that were offline can each have marked the same page.
        var pages: Set<String> = []
        let next = arranged(store.annotations(in: book).filter { $0.kind == .highlight || pages.insert($0.location).inserted })
        // The controls are for the passage they were opened on, which another device may have changed.
        if let shown, all.first(where: { $0.id == shown.id })?.location != next.first(where: { $0.id == shown.id })?.location { self.shown = nil }
        if next != all { all = next }
    }
    func rank(_ ids: [String]) {
        ranks = Dictionary(zip(ids, ids.indices), uniquingKeysWith: { first, _ in first })
        let next = arranged(all)
        if next != all { all = next }
    }
    private func arranged(_ list: [BookAnnotation]) -> [BookAnnotation] {
        list.allSatisfy { ranks[$0.id] != nil } ? list.sorted { ranks[$0.id]! < ranks[$1.id]! } : list
    }

    static let longestNote = 19_000
    private func keep(_ annotation: BookAnnotation, replacing old: [BookAnnotation] = []) {
        var kept = annotation
        kept.text = Self.limited(kept.text, 8_000); kept.chapter = Self.limited(kept.chapter, 1_000)
        kept.fraction = min(1, max(0, kept.fraction))
        store.save(kept, replacing: old, in: book); settle()
    }
    private func settle() { refresh(); store.sync(api: api) }
    private static func limited(_ text: String, _ most: Int) -> String {
        guard text.utf16.count > most else { return text }
        return String(text.utf16.prefix(most)) ?? String(text.utf16.prefix(most - 1)) ?? ""
    }

    /// Marks a passage. Earlier highlights it touches become part of it, with their notes.
    @discardableResult func highlight(_ passage: Passage) -> BookAnnotation {
        var old = passage.over.compactMap { id in all.first { $0.id == id } }, notes = old.map(\.note).filter { !$0.isEmpty }.joined(separator: "\n\n")
        // Notes too long to become one stay with the highlights they were written for.
        if notes.utf16.count > Self.longestNote { old = []; notes = "" }
        var mark = old.first ?? BookAnnotation(kind: .highlight, format: book.format, file: book.file, location: passage.location, fraction: passage.fraction, color: HighlightColor.latest.rawValue)
        if mark.location != passage.location || old.isEmpty {
            mark.location = passage.location; mark.text = passage.text; mark.chapter = passage.chapter; mark.fraction = passage.fraction
        }
        mark.note = notes
        if mark != old.first { keep(mark, replacing: Array(old.dropFirst())); NativeHaptic.impact("highlight") }
        return mark
    }
    func bookmark(_ page: Passage) {
        keep(BookAnnotation(kind: .bookmark, format: book.format, file: book.file, location: page.location, fraction: page.fraction, chapter: page.chapter, text: page.text))
        NativeHaptic.impact("bookmark")
    }
    func paint(_ id: String, _ color: HighlightColor) {
        HighlightColor.latest = color
        guard var mark = all.first(where: { $0.id == id }), mark.color != color.rawValue else { return }
        mark.color = color.rawValue; keep(mark)
    }
    /// Writes a note that was changed here. An untouched one may have been changed on another device meanwhile, and a highlight that was removed there comes back with what was written.
    func note(_ opened: BookAnnotation, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines), same = all.filter { $0.id == opened.id }
        let current = (same + highlights).first { $0.location == opened.location } ?? same.first
        guard text != opened.note, current != nil || !text.isEmpty else { return }
        var written = opened
        written.note = text
        keep(current.map { written.merged(from: opened, onto: $0) } ?? written.renewed())
    }
    func remove(_ ids: [String]) {
        let pages = Set(all.filter { $0.kind == .bookmark && ids.contains($0.id) }.map(\.location))
        let gone = store.annotations(in: book).filter { ids.contains($0.id) || $0.kind == .bookmark && pages.contains($0.location) }
        guard !gone.isEmpty else { return }
        store.remove(gone, in: book)
        settle()
    }
    func remove(bookmarks ids: [String]) { remove(ids); NativeHaptic.impact("bookmark") }

    /// As it reads in a message: the words, what was noted about them, and the book they are from.
    func text(of mark: BookAnnotation) -> String {
        [mark.kind == .highlight ? "“" + mark.text + "”" : mark.text, mark.note, mark.chapter.isEmpty ? title : title + ", " + mark.chapter].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    func export(_ place: (BookAnnotation) -> String) -> String {
        ([title] + all.map { mark in
            [[mark.chapter, place(mark)].filter { !$0.isEmpty }.joined(separator: ", "), mark.kind == .highlight ? "“" + mark.text + "”" : NativeStrings.current("Bookmark"), mark.note].filter { !$0.isEmpty }.joined(separator: "\n")
        }).joined(separator: "\n\n")
    }
}

// MARK: Selecting text

extension UIMenuBuilder {
    /// Puts highlighting first in the menu over selected text.
    @available(iOS 16, *) @MainActor func addHighlighting(_ highlight: ((Bool) -> Void)?) {
        guard system == .context, let highlight else { return }
        insertSibling(UIMenu(options: .displayInline, children: [
            UIAction(title: NativeStrings.current("Highlight"), image: UIImage(systemName: "highlighter")) { _ in highlight(false) },
            UIAction(title: NativeStrings.current("Add note"), image: UIImage(systemName: "note.text")) { _ in highlight(true) },
        ]), beforeMenu: .standardEdit)
    }
}
/// Before iOS 16 the whole app shares one menu over selected text, so the items only stay while a book is open.
@MainActor enum LegacySelectionMenu {
    static func show(_ shown: Bool) {
        if #available(iOS 16, *) { return }
        UIMenuController.shared.menuItems = shown ? [
            UIMenuItem(title: NativeStrings.current("Highlight"), action: #selector(ReaderWebView.highlightSelection(_:))),
            UIMenuItem(title: NativeStrings.current("Add note"), action: #selector(ReaderWebView.noteSelection(_:))),
        ] : nil
    }
    static func owns(_ action: Selector) -> Bool { action == #selector(ReaderWebView.highlightSelection(_:)) || action == #selector(ReaderWebView.noteSelection(_:)) }
}

// MARK: Over the page

/// The ribbon of a bookmarked page where the page is not drawn by the book's own engine.
struct ReaderRibbon: View {
    var body: some View {
        GeometryReader { space in
            Path { path in
                let size = space.size
                path.addLines([.zero, CGPoint(x: size.width, y: 0), CGPoint(x: size.width, y: size.height), CGPoint(x: size.width / 2, y: size.height - 8), CGPoint(x: 0, y: size.height)])
            }.fill(ReaderPalette.color(HighlightColor.underline.ink(dark: false)))
        }.frame(width: 18).accessibilityHidden(true).allowsHitTesting(false)
    }
}

/// What can be done with a highlight, right beside it.
struct HighlightControls: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var marks: ReaderMarks
    let palette: ReaderPalette
    /// What the page keeps free above and below its text.
    let clear: EdgeInsets
    @State private var height: CGFloat = 108
    private let width: CGFloat = 292
    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .topLeading) {
                if let shown = marks.shown, let mark = marks.all.first(where: { $0.id == shown.id }) {
                    Color.black.opacity(0.001).gesture(DragGesture(minimumDistance: 0).onEnded { _ in marks.shown = nil }).accessibilityHidden(true)
                    card(mark).frame(width: min(width, space.size.width - 16))
                        .background(GeometryReader { card in Color.clear.onAppear { height = card.size.height }.onChange(of: card.size.height) { height = $0 } })
                        .offset(x: min(max(8, shown.box.midX - width / 2), max(8, space.size.width - width - 8)), y: top(shown.box, in: space.size))
                        .transition(.opacity).accessibilityElement(children: .contain).accessibilityAddTraits(.isModal).accessibilityAction(.escape) { marks.shown = nil }
                }
            }.onChange(of: space.size) { _ in marks.shown = nil }
        }.environment(\.layoutDirection, .leftToRight).animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: marks.shown)
    }
    /// Above the passage, or below it where there is no room. One that fills the page has the card on top of its end.
    private func top(_ box: CGRect, in size: CGSize) -> CGFloat {
        let above = box.minY - height - 10, below = box.maxY + 10
        return above >= max(8, clear.top - 50) ? above : below + height <= size.height - 8 ? below : size.height - clear.bottom - height
    }
    private func card(_ mark: BookAnnotation) -> some View {
        VStack(spacing: 0) {
            if !mark.note.isEmpty {
                Button { edit(mark) } label: {
                    Text(mark.note).font(.callout).foregroundColor(.primary).lineLimit(4).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10).contentShape(Rectangle())
                }.accessibilityHint(l10n("Edit note"))
                Divider().padding(.horizontal, 12)
            }
            HStack(spacing: 0) {
                ForEach(HighlightColor.allCases) { color in
                    let chosen = mark.color == color.rawValue
                    Button { marks.paint(mark.id, color) } label: { Swatch(color: color, dark: palette.dark, chosen: chosen).frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle()) }
                        .accessibilityLabel(color.title).accessibilityAddTraits(chosen ? .isSelected : []).accessibilityIdentifier("highlight-" + color.rawValue)
                }
            }.padding(.horizontal, 6)
            Divider().padding(.horizontal, 12)
            HStack(spacing: 0) {
                action("note.text", l10n(mark.note.isEmpty ? "Add note" : "Edit note")) { edit(mark) }
                action("doc.on.doc", l10n("Copy")) { UIPasteboard.general.string = mark.text; marks.shown = nil }
                action("square.and.arrow.up", l10n("Share")) { marks.sharing = .init(text: marks.text(of: mark)); marks.shown = nil }
                action("trash", l10n("Remove highlight")) { marks.remove([mark.id]) }
            }.padding(.horizontal, 6)
        }.readerBarText().readerGlass(palette)
    }
    private func edit(_ mark: BookAnnotation) { marks.editing = mark; marks.shown = nil }
    private func action(_ symbol: String, _ label: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: symbol).font(.system(size: 18, weight: .medium)).frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle()) }
            .foregroundColor(.primary).accessibilityLabel(label)
    }
}
private struct Swatch: View {
    let color: HighlightColor
    let dark: Bool
    let chosen: Bool
    var body: some View {
        let ink = ReaderPalette.color(color.ink(dark: dark))
        ZStack {
            if color == .underline {
                Text(verbatim: "A").font(.system(size: 19, weight: .medium, design: .serif)).foregroundColor(.primary)
                ink.frame(width: 18, height: 2.5).offset(y: 12)
            } else { Circle().fill(ReaderPalette.color(dark ? color.ink(dark: true) : color.fill(dark: false))).frame(width: 26, height: 26) }
            if chosen { Circle().strokeBorder(ink, lineWidth: 2).frame(width: 36, height: 36) }
        }
    }
}

// MARK: Sheets

struct TextShareSheet: UIViewControllerRepresentable {
    let text: String
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [text], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ReaderMarkSheets: ViewModifier {
    @ObservedObject var marks: ReaderMarks
    func body(content: Content) -> some View {
        content
            .background(EmptyView().sheet(item: $marks.editing) { mark in HighlightNoteSheet(marks: marks, mark: mark) })
            .background(EmptyView().sheet(item: $marks.sharing) { TextShareSheet(text: $0.text) })
    }
}
extension View {
    /// The note editor and the share sheet, over whatever shows the highlights.
    func readerMarkSheets(_ marks: ReaderMarks) -> some View { modifier(ReaderMarkSheets(marks: marks)) }
}

@available(iOS 15, *)
private struct WritesAtOnce: ViewModifier {
    @FocusState private var writing: Bool
    func body(content: Content) -> some View { content.focused($writing).onAppear { DispatchQueue.main.async { writing = true } } }
}

/// Writes down a thought about a passage. However it closes, what was written stays.
private struct HighlightNoteSheet: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    let marks: ReaderMarks
    let mark: BookAnnotation
    @State private var text: String
    /// What was there before an edit that makes the note too long.
    @State private var fitting: String
    init(marks: ReaderMarks, mark: BookAnnotation) { self.marks = marks; self.mark = mark; _text = State(initialValue: mark.note); _fitting = State(initialValue: mark.note) }
    var body: some View {
        NativeNavigation {
            VStack(alignment: .leading, spacing: 14) {
                MarkedText(mark: mark, lines: 3)
                editor.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.padding(.horizontal, 20).padding(.top, 12)
                .navigationTitle(l10n("Note")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { presentation.wrappedValue.dismiss() } } }
        }.statusBar(hidden: true).readerSettingsSheet().readerSheetColors().onDisappear { marks.note(mark, text) }
            .onChange(of: text) { if $0.utf16.count > max(ReaderMarks.longestNote, fitting.utf16.count) { text = fitting } else { fitting = $0 } }
    }
    @ViewBuilder private var editor: some View {
        let editor = TextEditor(text: $text).font(.body).padding(.horizontal, -5).accessibilityLabel(l10n("Note")).accessibilityIdentifier("highlight-note")
        if #available(iOS 16, *) { editor.scrollContentBackground(.hidden).modifier(WritesAtOnce()) } else if #available(iOS 15, *) { editor.modifier(WritesAtOnce()) } else { editor }
    }
}

/// The words of a highlight beside a stroke of its colour.
private struct MarkedText: View {
    @Environment(\.colorScheme) private var scheme
    let mark: BookAnnotation
    let lines: Int
    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2).fill(ReaderPalette.color(HighlightColor.of(mark).ink(dark: scheme == .dark))).frame(width: 4)
            Text(mark.text).font(.system(.callout, design: .serif)).lineSpacing(2).lineLimit(lines).foregroundColor(.primary).frame(maxWidth: .infinity, alignment: .leading)
        }.fixedSize(horizontal: false, vertical: true)
    }
}

/// Everything marked in a book, in its order.
struct ReaderMarksSheet: View {
    private enum Filter: Hashable { case all, highlights, bookmarks }
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    @ObservedObject var marks: ReaderMarks
    /// Comics and books of whole pictures have no text to highlight.
    var highlights = true
    let place: (BookAnnotation) -> String
    let pick: (BookAnnotation) -> Void
    @State private var filter = Filter.all
    private var mixed: Bool { marks.all.contains { $0.kind == .highlight } && marks.all.contains { $0.kind == .bookmark } }
    private var listed: [BookAnnotation] {
        !mixed || filter == .all ? marks.all : marks.all.filter { ($0.kind == .highlight) == (filter == .highlights) }
    }
    private var chapters: [(title: String, marks: [BookAnnotation])] {
        listed.reduce(into: []) { groups, mark in
            if groups.last?.title == mark.chapter { groups[groups.count - 1].marks.append(mark) } else { groups.append((mark.chapter, [mark])) }
        }
    }
    var body: some View {
        NativeNavigation {
            Group { if marks.all.isEmpty { empty } else { list } }
                .navigationTitle(l10n(highlights ? "Bookmarks & Highlights" : "Bookmarks")).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        if !marks.all.isEmpty { Button { marks.sharing = .init(text: marks.export(place)) } label: { Image(systemName: "square.and.arrow.up") }.accessibilityLabel(l10n("Share all")) }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { presentation.wrappedValue.dismiss() } }
                }
        }.listeningSheet().readerSheetColors().readerMarkSheets(marks)
    }
    private var empty: some View {
        VStack(spacing: 12) {
            Image(systemName: highlights ? "highlighter" : "bookmark").font(.system(size: 34)).foregroundColor(ShelfStyle.secondaryText).accessibilityHidden(true)
            Text(l10n("Nothing marked yet")).font(.headline)
            Text(l10n(highlights ? "Select text to highlight it or add a note, or use the bookmark button to mark a page." : "Use the bookmark button to mark a page.")).font(.callout).foregroundColor(ShelfStyle.secondaryText).multilineTextAlignment(.center)
        }.frame(maxWidth: 320).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var list: some View {
        VStack(spacing: 0) {
            if mixed {
                Picker(l10n("Bookmarks & Highlights"), selection: $filter) {
                    Text(l10n("All")).tag(Filter.all); Text(l10n("Highlights", context: .reader)).tag(Filter.highlights); Text(l10n("Bookmarks")).tag(Filter.bookmarks)
                }.pickerStyle(SegmentedPickerStyle()).padding(.horizontal, 20).padding(.vertical, 8).frame(maxWidth: 480)
            }
            ShelfList {
                ForEach(Array(chapters.enumerated()), id: \.offset) { _, chapter in
                    Section(header: Text(chapter.title)) {
                        ForEach(chapter.marks) { mark in row(mark) }.onDelete { rows in marks.remove(rows.map { chapter.marks[$0].id }) }
                    }
                }
            }
        }
    }
    private func row(_ mark: BookAnnotation) -> some View {
        Button { pick(mark); presentation.wrappedValue.dismiss() } label: {
            VStack(alignment: .leading, spacing: 8) {
                if mark.kind == .highlight { MarkedText(mark: mark, lines: 5) } else {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "bookmark.fill").foregroundColor(ReaderPalette.color(HighlightColor.underline.ink(dark: false))).accessibilityLabel(l10n("Bookmark"))
                        Text(mark.text.isEmpty ? place(mark) : mark.text).font(mark.text.isEmpty ? .body : .system(.callout, design: .serif)).lineLimit(2)
                    }
                }
                if !mark.note.isEmpty {
                    Label { Text(mark.note).lineLimit(6) } icon: { Image(systemName: "note.text").foregroundColor(ShelfStyle.secondaryText) }.font(.callout)
                }
                Text([mark.kind == .bookmark && mark.text.isEmpty ? "" : place(mark), date(mark)].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption.monospacedDigit()).foregroundColor(ShelfStyle.secondaryText)
            }.foregroundColor(.primary).multilineTextAlignment(.leading).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.accessibilityElement(children: .combine).accessibilityIdentifier("reader-mark")
            .contextMenu {
                if mark.kind == .highlight {
                    Button { marks.editing = mark } label: { Label(l10n(mark.note.isEmpty ? "Add note" : "Edit note"), systemImage: "note.text") }
                    Button { UIPasteboard.general.string = mark.text } label: { Label(l10n("Copy"), systemImage: "doc.on.doc") }
                    Button { marks.sharing = .init(text: marks.text(of: mark)) } label: { Label(l10n("Share"), systemImage: "square.and.arrow.up") }
                }
                Button { marks.remove([mark.id]) } label: { Label(l10n(mark.kind == .highlight ? "Remove highlight" : "Remove bookmark"), systemImage: "trash") }
            }
    }
    private func date(_ mark: BookAnnotation) -> String {
        let format = DateFormatter()
        format.locale = l10n.language.locale; format.dateStyle = .medium; format.timeStyle = .none
        return format.string(from: Date(timeIntervalSince1970: mark.createdAt / 1000))
    }
}
