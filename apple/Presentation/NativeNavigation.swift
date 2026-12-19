import SwiftUI

/// Native navigation for catalog, reading and utility presentations, with the same legacy destination tree.
struct NativeNavigation<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        if #available(iOS 16, *) {
            NavigationStack { content }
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
        } else { content }
    }
}
