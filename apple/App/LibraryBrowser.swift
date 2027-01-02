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
                    CatalogPage(catalog: catalog, shown: shown).zIndex(shown ? 1 : 0)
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
    @Environment(\.tabRoom) private var tabRoom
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
            TabsInRoom(room: tabRoom) {
                LibraryPicker(catalogs: catalogs).padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 8)
                    .frame(width: fold?.leading).frame(maxWidth: .infinity, alignment: fold == nil ? .center : .leading)
            }
        }
    }
}

/// One tap per library: segments while their names fit, and a row to swipe through when they do not.
private struct LibraryPicker: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @ObservedObject private var kinds = LibraryKinds.shared
    @ObservedObject var catalogs: LibraryCatalogs

    var body: some View {
        if sizeCategory.isAccessibilityCategory { row }
        else if #available(iOS 16, *) { ViewThatFits(in: .horizontal) { segments; row } }
        else if catalogs.all.count <= 3 { segments } else { row }
    }

    private func browse(_ id: String) {
        guard id != catalogs.browsedID else { return }
        NativeHaptic.impact("library")
        catalogs.browse(id)
    }

    private var segments: some View {
        Picker(l10n("Change library"), selection: Binding(get: { catalogs.browsedID ?? "" }, set: browse)) {
            ForEach(catalogs.all) { catalog in Text(catalog.library.name).tag(catalog.id) }
        }.pickerStyle(SegmentedPickerStyle()).frame(maxWidth: 520).accessibilityIdentifier("library-picker")
    }

    private var row: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { ForEach(catalogs.all, content: choice) }.padding(.horizontal, 20)
            }.padding(.horizontal, -20).accessibilityIdentifier("library-row")
                .onAppear { if let id = catalogs.browsedID { reader.scrollTo(id, anchor: .center) } }
                .onChange(of: catalogs.browsedID) { id in withAnimation { reader.scrollTo(id ?? "", anchor: .center) } }
        }
    }

    private func choice(_ catalog: CatalogStore) -> some View {
        let chosen = catalog.id == catalogs.browsedID
        return Button { browse(catalog.id) } label: {
            Label(catalog.library.name, systemImage: kinds.symbol(catalog.library)).font(.subheadline.weight(.semibold)).lineLimit(1)
                .foregroundColor(chosen ? appearance.background : .primary)
                .padding(.horizontal, 14).padding(.vertical, 7).background(Capsule().fill(chosen ? Color.primary : appearance.card))
                .frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(PlainButtonStyle()).accessibilityAddTraits(chosen ? .isSelected : []).id(catalog.id)
    }
}

/// Leads back to the libraries when a title is open above them, as tapping the tab again does.
@MainActor final class LibraryRoot {
    fileprivate weak var page: UIViewController?
    func show() { page?.navigationController?.popToRootViewController(animated: false) }
}

struct LibraryRootMarker: UIViewControllerRepresentable {
    let root: LibraryRoot
    func makeUIViewController(context: Context) -> UIViewController {
        let page = UIViewController()
        page.view.isUserInteractionEnabled = false
        page.view.backgroundColor = .clear
        root.page = page
        return page
    }
    func updateUIViewController(_ page: UIViewController, context: Context) {}
}
