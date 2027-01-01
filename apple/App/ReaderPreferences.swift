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
    var textColor: Color { Self.color(text) }
    var secondaryColor: Color { Self.color(secondary) }
    var accentColor: Color { Self.color(accent) }
}

enum ReaderTheme: String, CaseIterable, Identifiable {
    case auto, light, sepia, gray, dark, black
    var id: String { rawValue }
    private static let paper = ReaderPalette(page: 0xffffff, text: 0x1c1c1e, secondary: 0x5f5f64, accent: 0x8c3116, dark: false, overrides: false)
    private static let night = ReaderPalette(page: 0x1c1c1e, text: 0xe3e3e6, secondary: 0xa1a1a8, accent: 0xefa58a, dark: true, overrides: true)
    private static let ink = ReaderPalette(page: 0x000000, text: 0xcfcfd3, secondary: 0x94949b, accent: 0xefa58a, dark: true, overrides: true)
    func palette(_ appearance: NativeAppearance) -> ReaderPalette {
        switch self {
        case .auto:
            if appearance == .black { return Self.ink }
            // The reader sets its own colour scheme, so the surrounding one no longer tells what the system uses.
            let dark = (appearance.scheme ?? (UIScreen.main.traitCollection.userInterfaceStyle == .dark ? .dark : .light)) == .dark
            return dark ? Self.night : Self.paper
        case .light: return Self.paper
        case .sepia: return ReaderPalette(page: 0xf6edda, text: 0x3b2d1f, secondary: 0x6b5744, accent: 0x87351a, dark: false, overrides: true)
        case .gray: return ReaderPalette(page: 0x47474b, text: 0xededf0, secondary: 0xcbcbd0, accent: 0xffc4ae, dark: true, overrides: true)
        case .dark: return Self.night
        case .black: return Self.ink
        }
    }
    @MainActor func name(_ l10n: NativeStrings) -> String {
        switch self {
        case .auto: return l10n("Automatic")
        case .light: return l10n("Light", context: .theme)
        case .sepia: return l10n("Sepia")
        case .gray: return l10n("Gray")
        case .dark: return l10n("Dark", context: .theme)
        case .black: return l10n("Black", context: .theme)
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
    var theme = ReaderTheme.auto.rawValue
    var font = ReaderFont.original.rawValue
    var scale = 100.0
    var spacing = 150.0
    var stroke = 0.0
    var spread = "auto"
    var fit: String? = nil
    var keepAwake = false
    var volume = "enabled"
    var volumeWhileListening = false
    var margins = "normal"
    var justified = true

    static let sizes = 70.0...250.0
    static let spacings = 110.0...220.0
    static let bold = 45.0
    var readerTheme: ReaderTheme { ReaderTheme(rawValue: theme) ?? .auto }
    var readerFont: ReaderFont { ReaderFont(rawValue: font) ?? .original }

    init() {}
    /// Preferences saved before a field existed keep every choice they hold.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let plain = ReaderPreferences()
        theme = try values.decodeIfPresent(String.self, forKey: .theme) ?? plain.theme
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

/// What a reader's settings sheet and the app's reading preferences share. Nil shows everything.
struct ReaderPreferenceSections: View {
    var content: ReaderContent?
    @ObservedObject private var preferences = ReaderPreferenceStore.shared
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.sizeCategory) private var sizeCategory
    var body: some View {
        Group {
            if content == nil { navigation }
            if content == nil || content == .text {
                Section {
                    StepRow(title: l10n("Font size"), value: $preferences.value.scale, range: ReaderPreferences.sizes, step: 10, smaller: "textformat.size.smaller", larger: "textformat.size.larger")
                }
            }
            Section(header: Text(l10n("Theme"))) { themes }
            if content == nil || content == .text { text; layout }
            if content == nil || content == .comic { comics }
            if content != nil { navigation }
            Section { Toggle(l10n("Keep screen awake"), isOn: $preferences.value.keepAwake) }
        }
    }
    private var themes: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: sizeCategory.isAccessibilityCategory ? 2 : 3), spacing: 10) {
            ForEach(ReaderTheme.allCases) { theme in
                let palette = theme.palette(appearance)
                let chosen = preferences.value.readerTheme == theme
                Button { preferences.value.theme = theme.rawValue } label: {
                    VStack(spacing: 2) {
                        Text("Aa").font(.system(.title3, design: .serif)).accessibilityHidden(true)
                        Text(theme.name(l10n)).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
                    }.foregroundColor(palette.textColor).frame(maxWidth: .infinity, minHeight: 60).padding(.horizontal, 4)
                        .background(palette.pageColor).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(chosen ? ShelfStyle.accent : Color(UIColor.separator), lineWidth: chosen ? 2.5 : 1))
                }.buttonStyle(PlainButtonStyle()).accessibilityLabel(theme.name(l10n))
                    .accessibilityAddTraits(chosen ? .isSelected : []).accessibilityIdentifier("reader-theme-" + theme.rawValue)
            }
        }.padding(.vertical, 6)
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
        // A book is only shown as finished once its last page is.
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
