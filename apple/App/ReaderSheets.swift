import SwiftUI

/// A sheet over the page keeps to light or dark with it, whatever the rest of the app uses.
private struct ReaderSheetColors: ViewModifier {
    @Environment(\.shelfAppearance) private var appearance
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    func body(content: Content) -> some View {
        let palette = preferences.value.palette(appearance)
        content.readerTint(palette).preferredColorScheme(palette.dark ? .dark : .light)
    }
}
extension View {
    /// Settings open over half the page, so a change shows on the text behind them. Glass would let that text and its
    /// pictures through, which is too much behind something to read.
    @ViewBuilder func readerSettingsSheet(height: CGFloat? = nil) -> some View {
        if #available(iOS 16.4, *) {
            let low = height.map { PresentationDetent.height($0) } ?? .medium
            presentationDetents([low, .large]).presentationDragIndicator(.visible).presentationBackgroundInteraction(.enabled(upThrough: low)).presentationBackground(Color(.secondarySystemBackground))
        } else if #available(iOS 16, *) {
            presentationDetents([height.map { .height($0) } ?? .medium, .large]).presentationDragIndicator(.visible)
        } else { self }
    }
    func readerSheetColors() -> some View { modifier(ReaderSheetColors()) }
}

/// How the page looks, over the lower half of it so each change shows at once.
struct ReaderThemeSheet: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    @Environment(\.verticalSizeClass) private var height
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @State private var brightness = Double(UIScreen.main.brightness)
    /// Vertical and fixed pages only turn.
    let scrolls: Bool
    var body: some View {
        NativeNavigation {
            ScrollView {
                VStack(spacing: 14) {
                    HStack(spacing: 1) {
                        size("textformat.size.smaller", -10, l10n("Smaller text")); size("textformat.size.larger", 10, l10n("Larger text"))
                    }.clipShape(Capsule())
                    HStack(spacing: 10) {
                        menu(ReaderAppearancePicker.choices(l10n).first { $0.id == preferences.value.appearance }) { ReaderAppearancePicker() }.accessibilityIdentifier("reader-appearance")
                        menu(ReaderMotionPicker.choices(l10n).first { $0.id == (scrolls || preferences.value.pageMotion != .scroll ? preferences.value.motion : PageMotion.slide.rawValue) }) { ReaderMotionPicker(scrolls: scrolls) }.accessibilityIdentifier("reader-motion")
                    }
                    HStack(spacing: 12) {
                        Image(systemName: "sun.min").accessibilityHidden(true)
                        Slider(value: $brightness, in: 0...1).accessibilityLabel(l10n("Brightness"))
                        Image(systemName: "sun.max").accessibilityHidden(true)
                    }.foregroundColor(ShelfStyle.secondaryText).padding(.horizontal, 8)
                    ReaderThemeGrid()
                    NavigationLink(destination: ShelfForm { ReaderPreferenceSections(content: .text) }.toggleStyle(SwitchToggleStyle(tint: ShelfStyle.accent)).navigationTitle(l10n("Customize")).navigationBarTitleDisplayMode(.inline).toolbar { done }) {
                        Label(l10n("Customize"), systemImage: "slider.horizontal.3").frame(maxWidth: .infinity, minHeight: 50).background(ReaderTile()).contentShape(Rectangle())
                    }.buttonStyle(PlainButtonStyle()).accessibilityIdentifier("reader-customize")
                }.padding(.horizontal, 20).padding(.vertical, 8)
            // On a tall screen a corner camera is above the sheet, so its inset would only push this off centre.
            }.ignoresSafeArea(.container, edges: height == .regular ? .horizontal : []).navigationTitle(l10n("Themes & Settings")).navigationBarTitleDisplayMode(.inline).toolbar { done }
        }.statusBar(hidden: true).readerSettingsSheet(height: 500).readerSheetColors().onChange(of: brightness) { UIScreen.main.brightness = CGFloat($0) }
    }
    private var done: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { presentation.wrappedValue.dismiss() } }
    }
    private func size(_ symbol: String, _ step: Double, _ label: String) -> some View {
        let next = preferences.value.scale + step, range = ReaderPreferences.sizes
        return Button { preferences.value.scale = min(max(next, range.lowerBound), range.upperBound) } label: {
            Image(systemName: symbol).font(.system(size: step > 0 ? 22 : 16, weight: .medium)).frame(maxWidth: .infinity, minHeight: 50).background(Color(UIColor.tertiarySystemFill)).contentShape(Rectangle())
        }.buttonStyle(PlainButtonStyle()).disabled(!range.contains(next)).accessibilityLabel(label).accessibilityValue(ReaderText.percent(preferences.value.scale / 100))
    }
    private func menu<Content: View>(_ chosen: ReaderChoice?, @ViewBuilder _ picker: () -> Content) -> some View {
        Menu { picker().pickerStyle(InlinePickerStyle()) } label: {
            HStack(spacing: 8) {
                Image(systemName: chosen?.symbol ?? "circle").accessibilityHidden(true)
                Text(chosen?.title ?? "").lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.medium)).foregroundColor(ShelfStyle.secondaryText).accessibilityHidden(true)
            }.foregroundColor(.primary).padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 50).background(ReaderTile()).contentShape(Rectangle())
        }
    }
}
private struct ReaderTile: View {
    var body: some View { RoundedRectangle(cornerRadius: 25, style: .continuous).fill(Color(UIColor.tertiarySystemFill)) }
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
                            if let label = chapter.label {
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
            }.listStyle(PlainListStyle())
                // The list has no rows to scroll to until it has been laid out.
                .onAppear { if let current { DispatchQueue.main.async { scroll.scrollTo(current, anchor: .center) } } }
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

@available(iOS 15, *)
private struct TypesAtOnce: ViewModifier {
    @FocusState private var typing: Bool
    let wanted: Bool
    func body(content: Content) -> some View {
        content.focused($typing).onAppear { if wanted { DispatchQueue.main.async { typing = true } } }
    }
}
extension View {
    /// A new search starts with the keyboard up; coming back to one leaves its results in view.
    @ViewBuilder fileprivate func typesAtOnce(_ wanted: Bool) -> some View {
        if #available(iOS 15, *) { modifier(TypesAtOnce(wanted: wanted)) } else { self }
    }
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
                        .disableAutocorrection(true).autocapitalization(.none).accessibilityIdentifier("reader-search-query").typesAtOnce(query.isEmpty)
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
