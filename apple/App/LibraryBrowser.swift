import SwiftUI

/// The libraries side by side. Each page stays open once visited, so switching returns to the same place, order and filter.
struct LibraryBrowser: View {
    @Environment(\.shelfAppearance) private var appearance
    @Environment(\.nativeStrings) private var l10n
    @ObservedObject var catalogs: LibraryCatalogs

    var body: some View {
        if let browsed = catalogs.browsed {
            ZStack {
                ForEach(catalogs.all.filter { catalogs.visited.contains($0.id) }) { catalog in
                    let shown = catalog === browsed
                    CatalogPage(catalog: catalog)
                        .opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown).zIndex(shown ? 1 : 0)
                }
            }.modifier(LibraryPickerPlacement(catalogs: catalogs))
                .background(appearance.background.edgesIgnoringSafeArea(.all))
                .navigationTitle(catalogs.all.count > 1 ? l10n("Library") : browsed.library.name)
                .navigationBarTitleDisplayMode(.inline)
                .modifier(CatalogTools(catalog: browsed))
        } else {
            ScrollView { NoLibraries().padding(24) }
                .background(appearance.background)
                .navigationTitle(l10n("Library")).navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Puts the libraries below the navigation bar, or inside it where height is scarce.
private struct LibraryPickerPlacement: ViewModifier {
    @Environment(\.bookFold) private var fold
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.shelfAppearance) private var appearance
    @ObservedObject var catalogs: LibraryCatalogs

    private var several: Bool { catalogs.all.count > 1 }
    private var inBar: Bool {
        if #available(iOS 16, *) { return heightClass == .compact && fold == nil }
        return false
    }

    /// The layout changes only inside the slots, because replacing `content` would lose every page's place.
    func body(content: Content) -> some View {
        if #available(iOS 16, *) {
            pinned(content).toolbar {
                if several && inBar { ToolbarItem(placement: .principal) { LibraryPicker(catalogs: catalogs).frame(minWidth: 240) } }
            }
        } else if #available(iOS 15, *) {
            content.safeAreaInset(edge: .top, spacing: 0) { strip.background(appearance.background) }
        } else {
            VStack(spacing: 0) { strip; content }
        }
    }

    @available(iOS 16, *) @ViewBuilder private func pinned(_ content: Content) -> some View {
        #if ABS_SDK_26
        if #available(iOS 26, *) { content.safeAreaBar(edge: .top, spacing: 0) { strip } }
        else { content.safeAreaInset(edge: .top, spacing: 0) { strip.background(appearance.background) } }
        #else
        content.safeAreaInset(edge: .top, spacing: 0) { strip.background(appearance.background) }
        #endif
    }

    @ViewBuilder private var strip: some View {
        if several && !inBar {
            LibraryPicker(catalogs: catalogs).padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 8)
                .frame(width: fold?.leading).frame(maxWidth: .infinity, alignment: fold == nil ? .center : .leading)
        }
    }
}

/// One tap per library while their names fit, and a menu when they do not.
private struct LibraryPicker: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @ObservedObject private var kinds = LibraryKinds.shared
    @ObservedObject var catalogs: LibraryCatalogs

    var body: some View {
        if sizeCategory.isAccessibilityCategory { menu }
        else if #available(iOS 16, *) {
            ViewThatFits(in: .horizontal) { segments; menu }.frame(maxWidth: 520)
        } else if catalogs.all.count <= 3 { segments } else { menu }
    }

    private var selection: Binding<String> {
        Binding(get: { catalogs.browsedID ?? "" }, set: { id in
            guard id != catalogs.browsedID else { return }
            NativeHaptic.impact("library")
            catalogs.browse(id)
        })
    }

    private var choices: some View {
        ForEach(catalogs.all) { catalog in Text(catalog.library.name).tag(catalog.id) }
    }

    private var segments: some View {
        Picker(l10n("Change library"), selection: selection) { choices }
            .pickerStyle(SegmentedPickerStyle()).accessibilityIdentifier("library-picker")
    }

    private var menu: some View {
        Menu {
            Picker(l10n("Change library"), selection: selection) {
                ForEach(catalogs.all) { catalog in
                    Label(catalog.library.name, systemImage: kinds.symbol(catalog.library)).tag(catalog.id)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(catalogs.browsed?.library.name ?? "").font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).accessibilityHidden(true)
            }.foregroundColor(.primary).padding(.horizontal, 16).padding(.vertical, 8).frame(minHeight: 44)
                .background(Capsule().fill(appearance.card))
        }.accessibilityLabel(l10n("Change library")).accessibilityValue(catalogs.browsed?.library.name ?? "")
            .accessibilityIdentifier("library-menu")
    }
}
