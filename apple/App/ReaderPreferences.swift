import SwiftUI
import Combine

/// Every text colour reaches 4.5:1 (WCAG 1.4.3) on its own page.
struct ReaderPalette: Equatable {
    let page: UInt32
    let text: UInt32
    let secondary: UInt32
    let accent: UInt32
    let dark: Bool
    /// Whether the page replaces the publisher's colours, which are chosen for white paper.
    let overrides: Bool
    static func css(_ value: UInt32) -> String { String(format: "#%06x", value) }
    static func color(_ value: UInt32) -> Color {
        Color(red: Double(value >> 16 & 0xff) / 255, green: Double(value >> 8 & 0xff) / 255, blue: Double(value & 0xff) / 255)
    }
    var pageColor: Color { Self.color(page) }
    /// What floats over a page: a dark one needs its controls lighter than itself to be seen at all.
    var controlColor: Color { dark ? Self.color([16, 8, 0].reduce(0) { $0 | (((page >> $1) & 0xff) * 86 / 100 + 36) << $1 }) : pageColor }
    /// The page with a highlighter drawn over it, no stronger than the text on it can bear.
    func washed(_ ink: UInt32) -> UInt32 {
        let washes = stride(from: UInt32(100), through: 30, by: -5).map { strength in
            [16, 8, 0].reduce(UInt32(0)) {
                let paper = (page >> $1) & 0xff, wash = (ink >> $1) & 0xff
                return $0 | (dark ? 255 - (255 - paper) * (255 - wash * strength / 100) / 255 : paper * (255 - (255 - wash) * strength / 100) / 255) << $1
            }
        }
        return washes.first { Self.contrast(text, $0) >= 4.5 } ?? washes[washes.count - 1]
    }
    private static func contrast(_ one: UInt32, _ other: UInt32) -> Double {
        let light = [one, other].map { color in
            zip([16, 8, 0], [0.2126, 0.7152, 0.0722]).reduce(0.05) {
                let value = Double((color >> $1.0) & 0xff) / 255
                return $0 + $1.1 * (value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4))
            }
        }
        return max(light[0], light[1]) / min(light[0], light[1])
    }
    var textColor: Color { Self.color(text) }
    var secondaryColor: Color { Self.color(secondary) }
    var accentColor: Color { Self.color(accent) }
}

/// A page's colours by day and by night, and the lettering that goes with them until the reader picks another.
enum ReaderTheme: String, CaseIterable, Identifiable {
    case original, quiet, paper, bold, calm, focus
    var id: String { rawValue }
    func palette(dark: Bool) -> ReaderPalette {
        switch (self, dark) {
        case (.original, false): return .init(page: 0xffffff, text: 0x1c1c1e, secondary: 0x6a6a70, accent: 0x8c3116, dark: false, overrides: false)
        case (.original, true): return .init(page: 0x000000, text: 0xe0e0e4, secondary: 0x94949b, accent: 0xefa58a, dark: true, overrides: true)
        case (.quiet, false): return .init(page: 0x47474b, text: 0xededf0, secondary: 0xcbcbd0, accent: 0xffc4ae, dark: true, overrides: true)
        case (.quiet, true): return .init(page: 0x0c0c0d, text: 0x98989e, secondary: 0x85858b, accent: 0xc98a72, dark: true, overrides: true)
        case (.paper, false): return .init(page: 0xeeede9, text: 0x1d1c1a, secondary: 0x62605a, accent: 0x8a2f15, dark: false, overrides: true)
        case (.paper, true): return .init(page: 0x1c1c1e, text: 0xe3e3e6, secondary: 0xa1a1a8, accent: 0xefa58a, dark: true, overrides: true)
        case (.bold, false): return .init(page: 0xffffff, text: 0x0a0a0a, secondary: 0x5f5f64, accent: 0x8c3116, dark: false, overrides: false)
        case (.bold, true): return .init(page: 0x000000, text: 0xffffff, secondary: 0xa1a1a8, accent: 0xffb297, dark: true, overrides: true)
        case (.calm, false): return .init(page: 0xf2e5cb, text: 0x392b1c, secondary: 0x6b563e, accent: 0x85341a, dark: false, overrides: true)
        case (.calm, true): return .init(page: 0x3b3129, text: 0xf1e3cb, secondary: 0xc2b097, accent: 0xf5b294, dark: true, overrides: true)
        case (.focus, false): return .init(page: 0xfffcf3, text: 0x17150e, secondary: 0x66604f, accent: 0x8a2f15, dark: false, overrides: true)
        case (.focus, true): return .init(page: 0x17150f, text: 0xf1ebda, secondary: 0xa39c89, accent: 0xefa58a, dark: true, overrides: true)
        }
    }
    var lettering: (font: ReaderFont, bold: Bool, spacing: Double, letters: Double, words: Double) {
        switch self {
        case .original: return (.original, false, 150, 0, 0)
        case .quiet: return (.serif, false, 150, 0, 0)
        case .paper: return (.charter, false, 150, 0, 0)
        case .bold: return (.sans, true, 150, 0, 0)
        case .calm: return (.iowan, false, 160, 1, 0)
        case .focus: return (.avenir, false, 170, 1, 5)
        }
    }
    @MainActor func name(_ l10n: NativeStrings) -> String {
        switch self {
        case .original: return l10n("Original")
        case .quiet: return l10n("Quiet", context: .theme)
        case .paper: return l10n("Paper", context: .theme)
        case .bold: return l10n("Bold", context: .theme)
        case .calm: return l10n("Calm", context: .theme)
        case .focus: return l10n("Focus", context: .theme)
        }
    }
}

enum ReaderFont: String, CaseIterable, Identifiable {
    case original, serif, georgia, palatino, charter, iowan, sans = "sans-serif", avenir, monospace
    var id: String { rawValue }
    /// Empty keeps the typeface the publisher chose.
    var css: String {
        switch self {
        case .original: return ""
        case .serif: return "ui-serif, \"New York\", Georgia, \"Hiragino Mincho ProN\", \"Songti SC\", serif"
        case .georgia: return "Georgia, serif"
        case .palatino: return "Palatino, \"Palatino Linotype\", serif"
        case .charter: return "Charter, serif"
        case .iowan: return "\"Iowan Old Style\", serif"
        case .sans: return "-apple-system, system-ui, sans-serif"
        case .avenir: return "\"Avenir Next\", sans-serif"
        case .monospace: return "ui-monospace, Menlo, monospace"
        }
    }
    @MainActor func name(_ l10n: NativeStrings) -> String {
        switch self {
        case .original: return l10n("Original")
        case .serif: return l10n("Serif")
        case .georgia: return "Georgia"
        case .palatino: return "Palatino"
        case .charter: return "Charter"
        case .iowan: return "Iowan"
        case .sans: return l10n("Sans serif")
        case .avenir: return "Avenir Next"
        case .monospace: return l10n("Monospace")
        }
    }
    var sample: Font {
        switch self {
        case .original, .serif: return .system(.title2, design: .serif)
        case .georgia: return .custom("Georgia", size: 22, relativeTo: .title2)
        case .palatino: return .custom("Palatino-Roman", size: 22, relativeTo: .title2)
        case .charter: return .custom("Charter-Roman", size: 22, relativeTo: .title2)
        case .iowan: return .custom("IowanOldStyle-Roman", size: 22, relativeTo: .title2)
        case .sans: return .system(.title2)
        case .avenir: return .custom("AvenirNext-Regular", size: 22, relativeTo: .title2)
        case .monospace: return .system(.title2, design: .monospaced)
        }
    }
}

struct ReaderPreferences: Codable, Equatable {
    var theme = ReaderTheme.original.rawValue
    /// The page's day or night side: auto, light or dark.
    var appearance = "auto"
    var motion = PageMotion.curl.rawValue
    var font = ReaderFont.original.rawValue
    var scale = 100.0
    var spacing = 150.0
    var stroke = 0.0
    var letters = 0.0
    var words = 0.0
    var spread = "auto"
    var fit: String? = nil
    var keepAwake = false
    var volume = "enabled"
    var volumeWhileListening = false
    var margins = "normal"
    var justified = true
    /// Either margin turns to the next page, for reading with one hand.
    var bothMargins = false
    /// Goes up when a new default has to reach readers whose saved choice was only the old one.
    private var edition = 1

    static let sizes = 70.0...300.0
    static let spacings = 110.0...300.0
    static let letterings = 0.0...15.0
    static let wordings = 0.0...50.0
    static let bold = 45.0
    var readerTheme: ReaderTheme { ReaderTheme(rawValue: theme) ?? .original }
    var pageMotion: PageMotion { PageMotion(rawValue: motion) ?? .curl }
    var readerFont: ReaderFont { ReaderFont(rawValue: font) ?? .original }

    func isDark(_ shelf: NativeAppearance) -> Bool {
        // The reader sets its own colour scheme, so the surrounding one no longer tells what the system uses.
        appearance == "auto" ? (shelf.scheme ?? (UIScreen.main.traitCollection.userInterfaceStyle == .dark ? .dark : .light)) == .dark : appearance == "dark"
    }
    func palette(_ shelf: NativeAppearance) -> ReaderPalette { readerTheme.palette(dark: isDark(shelf)) }
    /// The size and the margins suit the reader's eyes and hands, so a theme leaves them alone.
    mutating func choose(_ theme: ReaderTheme) {
        self.theme = theme.rawValue
        let style = theme.lettering
        font = style.font.rawValue; stroke = style.bold ? Self.bold : 0; spacing = style.spacing; letters = style.letters; words = style.words
    }
    var followsTheme: Bool {
        var plain = self
        plain.choose(readerTheme)
        return plain == self
    }
    private static let earlier = ["auto": ("original", "auto"), "light": ("original", "light"), "sepia": ("calm", "light"), "gray": ("quiet", "light"), "dark": ("paper", "dark"), "black": ("original", "dark")]

    init() {}
    /// Preferences saved before a field existed keep every choice they hold.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let plain = ReaderPreferences()
        theme = try values.decodeIfPresent(String.self, forKey: .theme) ?? plain.theme
        appearance = try values.decodeIfPresent(String.self, forKey: .appearance) ?? plain.appearance
        // Before pages had a day and a night side, each theme was one or the other.
        if let (theme, appearance) = Self.earlier[theme] { self.theme = theme; self.appearance = appearance }
        motion = try values.decodeIfPresent(String.self, forKey: .motion) ?? plain.motion
        // Saving any choice also saved the sliding pages that used to be the default.
        if try values.decodeIfPresent(Int.self, forKey: .edition) == nil, motion == PageMotion.slide.rawValue { motion = plain.motion }
        letters = min(max(try values.decodeIfPresent(Double.self, forKey: .letters) ?? plain.letters, Self.letterings.lowerBound), Self.letterings.upperBound)
        words = min(max(try values.decodeIfPresent(Double.self, forKey: .words) ?? plain.words, Self.wordings.lowerBound), Self.wordings.upperBound)
        bothMargins = try values.decodeIfPresent(Bool.self, forKey: .bothMargins) ?? plain.bothMargins
        font = try values.decodeIfPresent(String.self, forKey: .font) ?? plain.font
        scale = min(max(try values.decodeIfPresent(Double.self, forKey: .scale) ?? plain.scale, Self.sizes.lowerBound), Self.sizes.upperBound)
        spacing = min(max(try values.decodeIfPresent(Double.self, forKey: .spacing) ?? plain.spacing, Self.spacings.lowerBound), Self.spacings.upperBound)
        stroke = try values.decodeIfPresent(Double.self, forKey: .stroke) ?? plain.stroke
        spread = try values.decodeIfPresent(String.self, forKey: .spread) ?? plain.spread
        fit = try values.decodeIfPresent(String.self, forKey: .fit)
        keepAwake = try values.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? plain.keepAwake
        volume = try values.decodeIfPresent(String.self, forKey: .volume) ?? plain.volume
        volumeWhileListening = try values.decodeIfPresent(Bool.self, forKey: .volumeWhileListening) ?? plain.volumeWhileListening
        margins = try values.decodeIfPresent(String.self, forKey: .margins) ?? plain.margins
        justified = try values.decodeIfPresent(Bool.self, forKey: .justified) ?? plain.justified
    }
}

// One persisted value is shared by Settings and every reader; a reader never writes back a stale copy.
@MainActor final class ReaderPreferenceStore: ObservableObject {
    static let shared = ReaderPreferenceStore()
    private static let key = "previewEPUBPreferences"
    @Published var value: ReaderPreferences {
        didSet { if value != oldValue, let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: Self.key) } }
    }
    private let defaults: UserDefaults
    private var defaultsChanges: AnyCancellable?
    private static func read(_ defaults: UserDefaults) -> ReaderPreferences {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(ReaderPreferences.self, from: $0) } ?? ReaderPreferences()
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

enum ReaderContent { case text, comic, pages }

/// The six themes as small pages in their own colours and letters.
struct ReaderThemeGrid: View {
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.sizeCategory) private var sizeCategory
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: sizeCategory.isAccessibilityCategory ? 2 : 3), spacing: 12) {
            ForEach(ReaderTheme.allCases) { theme in
                let palette = theme.palette(dark: preferences.value.isDark(appearance)), chosen = preferences.value.readerTheme == theme
                Button { preferences.value.choose(theme) } label: {
                    VStack(spacing: 2) {
                        Text("Aa").font(theme.lettering.font.sample).fontWeight(theme.lettering.bold ? .bold : .regular).accessibilityHidden(true)
                        Text(theme.name(l10n)).font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                    }.foregroundColor(palette.textColor).frame(maxWidth: .infinity, minHeight: 78).padding(.horizontal, 4)
                        .background(palette.pageColor).clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(chosen ? ShelfStyle.accent : Color(UIColor.separator), lineWidth: chosen ? 2.5 : 1))
                }.buttonStyle(PlainButtonStyle()).accessibilityLabel(theme.name(l10n))
                    .accessibilityAddTraits(chosen ? .isSelected : []).accessibilityIdentifier("reader-theme-" + theme.rawValue)
            }
        }
    }
}

struct ReaderChoice: Identifiable { let id: String; let title: String; let symbol: String }

struct ReaderAppearancePicker: View {
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        Picker(l10n("Appearance"), selection: $preferences.value.appearance) {
            ForEach(Self.choices(l10n)) { Label($0.title, systemImage: $0.symbol).tag($0.id) }
        }
    }
    static func choices(_ l10n: NativeStrings) -> [ReaderChoice] {
        [.init(id: "auto", title: l10n("Automatic"), symbol: "circle.lefthalf.filled"), .init(id: "light", title: l10n("Light", context: .theme), symbol: "sun.max"), .init(id: "dark", title: l10n("Dark", context: .theme), symbol: "moon")]
    }
}

struct ReaderMotionPicker: View {
    var scrolls = true
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        let chosen = Binding(get: { scrolls || preferences.value.pageMotion != .scroll ? preferences.value.motion : PageMotion.curl.rawValue }, set: { preferences.value.motion = $0 })
        Picker(l10n("Page turning"), selection: chosen) {
            ForEach(Self.choices(l10n).filter { scrolls || $0.id != PageMotion.scroll.rawValue }) { Label($0.title, systemImage: $0.symbol).tag($0.id) }
        }
    }
    static func choices(_ l10n: NativeStrings) -> [ReaderChoice] {
        PageMotion.allCases.map {
            switch $0 {
            case .slide: return .init(id: $0.rawValue, title: l10n("Slide"), symbol: "arrow.left.arrow.right")
            case .curl: return .init(id: $0.rawValue, title: l10n("Curl"), symbol: "book")
            case .fade: return .init(id: $0.rawValue, title: l10n("Fade"), symbol: "circle.dashed")
            case .scroll: return .init(id: $0.rawValue, title: l10n("Scroll"), symbol: "arrow.up.arrow.down")
            }
        }
    }
}

/// What a reader's settings sheet and the app's reading preferences share. Nil shows everything.
struct ReaderPreferenceSections: View {
    var content: ReaderContent?
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        Group {
            if content == nil { navigation }
            if content == nil {
                Section { StepRow(title: l10n("Font size"), value: $preferences.value.scale, range: ReaderPreferences.sizes, step: 10, smaller: "textformat.size.smaller", larger: "textformat.size.larger") }
            }
            if content != .text {
                Section(header: Text(l10n("Theme"))) { ReaderThemeGrid().padding(.vertical, 8); ReaderAppearancePicker() }
            }
            if content == nil || content == .text { text; layout }
            if content == nil || content == .comic { comics }
            if content != nil { navigation }
            Section { Toggle(l10n("Keep screen awake"), isOn: $preferences.value.keepAwake) }
            if content == .text, !preferences.value.followsTheme {
                Section { Button(l10n("Reset theme")) { preferences.value.choose(preferences.value.readerTheme) } }
            }
        }
    }
    private var text: some View {
        Section(header: Text(l10n("Font"))) {
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ReaderFont.allCases) { font in
                            let chosen = preferences.value.readerFont == font
                            Button { preferences.value.font = font.rawValue } label: {
                                VStack(spacing: 2) {
                                    Text("Aa").font(font.sample).accessibilityHidden(true)
                                    Text(font.name(l10n)).font(.caption)
                                }.foregroundColor(.primary).frame(minWidth: 72, minHeight: 60).padding(.horizontal, 6)
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(chosen ? ShelfStyle.accent : Color(UIColor.separator), lineWidth: chosen ? 2.5 : 1))
                            }.buttonStyle(PlainButtonStyle()).accessibilityLabel(font.name(l10n)).id(font)
                                .accessibilityAddTraits(chosen ? .isSelected : []).accessibilityIdentifier("reader-font-" + font.rawValue)
                        }
                    }.padding(.horizontal, 20).padding(.vertical, 6)
                }.onAppear { scroll.scrollTo(preferences.value.readerFont, anchor: .center) }
            }.listRowInsets(EdgeInsets())
            Toggle(l10n("Bold text"), isOn: Binding(get: { preferences.value.stroke > 0 }, set: { preferences.value.stroke = $0 ? ReaderPreferences.bold : 0 }))
        }
    }
    private var layout: some View {
        Section(header: Text(l10n("Layout"))) {
            StepRow(title: l10n("Line spacing"), value: $preferences.value.spacing, range: ReaderPreferences.spacings, step: 10, smaller: "minus", larger: "plus")
            StepRow(title: l10n("Letter spacing"), value: $preferences.value.letters, range: ReaderPreferences.letterings, step: 1, smaller: "minus", larger: "plus")
            StepRow(title: l10n("Word spacing"), value: $preferences.value.words, range: ReaderPreferences.wordings, step: 5, smaller: "minus", larger: "plus")
            Picker(l10n("Margins"), selection: $preferences.value.margins) {
                Text(l10n("Narrow")).tag("narrow"); Text(l10n("Normal")).tag("normal"); Text(l10n("Wide")).tag("wide")
            }
            Picker(l10n("Pages"), selection: $preferences.value.spread) {
                Text(l10n("Automatic")).tag("auto"); Text(l10n("Single page")).tag("none"); Text(l10n("Two pages")).tag("always")
            }
            Toggle(l10n("Justify text"), isOn: $preferences.value.justified)
        }
    }
    private var comics: some View {
        Section(header: Text(content == nil ? l10n("Comics") : l10n("Layout"))) {
            Picker(l10n("Page fit"), selection: Binding(get: { preferences.value.fit ?? "page" }, set: { preferences.value.fit = $0 })) {
                Text(l10n("Fit page")).tag("page"); Text(l10n("Fit width")).tag("width")
            }
            if content == .comic {
                Picker(l10n("Pages"), selection: $preferences.value.spread) {
                    Text(l10n("Automatic")).tag("auto"); Text(l10n("Single page")).tag("none"); Text(l10n("Two pages")).tag("always")
                }
            }
        }
    }
    private var navigation: some View {
        Section(header: Text(l10n("Navigation"))) {
            if content == nil { ReaderMotionPicker() }
            Toggle(l10n("Tap either margin for the next page"), isOn: $preferences.value.bothMargins)
            Picker(l10n("Volume buttons"), selection: $preferences.value.volume) {
                Text(l10n("Enabled")).tag("enabled"); Text(l10n("Mirrored")).tag("mirrored"); Text(l10n("Off")).tag("none")
            }.accessibilityIdentifier("reader-volume-mode")
            if preferences.value.volume != "none" {
                Toggle(l10n("While listening"), isOn: $preferences.value.volumeWhileListening)
                    .accessibilityLabel(l10n("Use volume buttons to navigate during playback"))
            }
        }
    }
}

private struct StepRow: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let smaller: String
    let larger: String
    var body: some View {
        Group {
            if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 0) { Text(title); HStack(spacing: 4) { buttons } }
            } else {
                HStack(spacing: 4) { Text(title); Spacer(minLength: 8); buttons }
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(ReaderText.percent(value / 100))
            .accessibilityAdjustableAction { direction in
                switch direction { case .increment: change(by: step); case .decrement: change(by: -step); @unknown default: break }
            }
    }
    @ViewBuilder private var buttons: some View {
        button(smaller, by: -step)
        Text(ReaderText.percent(value / 100)).font(.callout.monospacedDigit()).foregroundColor(ShelfStyle.secondaryText).frame(minWidth: 52)
        button(larger, by: step)
    }
    private func change(by amount: Double) { value = min(max(value + amount, range.lowerBound), range.upperBound) }
    private func button(_ symbol: String, by amount: Double) -> some View {
        Button { change(by: amount) } label: { Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle()) }
            .buttonStyle(BorderlessButtonStyle())
            .disabled(amount < 0 ? value <= range.lowerBound : value >= range.upperBound)
    }
}

enum ReaderText {
    static func percent(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .percent
        // Rounding up would show 100% before the end.
        formatter.roundingMode = .down
        return formatter.string(from: NSNumber(value: value + 1e-9)) ?? ""
    }
}

struct NativeReadingSettings: View {
    @AppStorage("previewPDFContinuous") private var continuous = false
    @Environment(\.nativeStrings) private var l10n
    var body: some View {
        ShelfForm {
            ReaderPreferenceSections()
            Section(header: Text("PDF")) { Toggle(l10n("Continuous scrolling"), isOn: $continuous) }
        }.navigationTitle(l10n("Reading preferences")).navigationBarTitleDisplayMode(.inline)
    }
}
