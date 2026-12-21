import SwiftUI

/// Native navigation for catalog, reading and utility presentations, with the same legacy destination tree.
struct NativeNavigation<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        if #available(iOS 16, *) {
            NavigationStack { content }
                #if os(iOS)
                .modifier(PhonePages())
                #endif
        } else {
            NavigationView { content }.navigationViewStyle(StackNavigationViewStyle())
        }
    }
}

extension View {
    @ViewBuilder func catalogDestination<Destination: View>(isPresented: Binding<Bool>, @ViewBuilder destination: () -> Destination) -> some View {
        if #available(iOS 16, *) {
            navigationDestination(isPresented: isPresented, destination: destination)
        } else {
            background(NavigationLink(destination: destination(), isActive: isPresented) { EmptyView() }.hidden())
        }
    }
}

/// Keeps list and form rows in a readable column when the window is regular width,
/// such as an unfolded iPhone Duo or an iPad, instead of stretching phone rows edge to edge.
struct ReadableScrollColumn: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .body) private var readableWidth: CGFloat = 672
    @State private var width: CGFloat = 0
    func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content
                .contentMargins(.horizontal, sizeClass == .regular ? max(0, (width - readableWidth) / 2) : 0, for: .scrollContent)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                #if os(iOS)
                .modifier(PhonePage())
                #endif
        } else { content }
    }
}

#if os(iOS)
private struct PhonePages: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            GeometryReader { geometry in
                let fold = FoldSplit(geometry)
                content.environment(\.bookFold, fold?.horizontal == false ? fold : nil)
                    .environment(\.pageWidth, geometry.size.width)
            }
        } else { content }
    }
}

private struct BookFoldKey: EnvironmentKey {
    static let defaultValue: FoldSplit? = nil
}

private struct PageWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var pageWidth: CGFloat? {
        get { self[PageWidthKey.self] }
        set { self[PageWidthKey.self] = newValue }
    }

    var bookFold: FoldSplit? {
        get { self[BookFoldKey.self] }
        set { self[BookFoldKey.self] = newValue }
    }
}

/// Keep one navigation stack and scroll view alive as the usable page changes.
struct PhonePage: ViewModifier {
    @Environment(\.bookFold) private var fold
    func body(content: Content) -> some View {
        if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            GeometryReader { proxy in
                // Rows and grid cells contribute 20 pt of the 32 pt handle clearance.
                let additionalInset: CGFloat = 32 - 20
                content
                    .safeAreaPadding(.leading, max(0, additionalInset - proxy.safeAreaInsets.leading))
                    .safeAreaPadding(.trailing, fold != nil ? 20 : max(0, additionalInset - proxy.safeAreaInsets.trailing))
                    .frame(width: fold?.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else { content }
    }
}

struct InlinePageContent<Content: View>: View {
    @Environment(\.bookFold) private var fold
    @ViewBuilder var content: () -> Content
    var body: some View {
        if fold == nil { content() }
    }
}

struct FacingPage<Content: View>: View {
    @Environment(\.bookFold) private var fold
    @ViewBuilder var content: () -> Content
    var body: some View {
        if let fold {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }.frame(width: fold.trailing)
        }
    }
}
#endif
