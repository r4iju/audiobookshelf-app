import SwiftUI

/// Puts the tabs away while the reader moves down a page and brings them back on the way up.
@MainActor final class TabRoom: ObservableObject {
    @Published private(set) var away = false
    func set(_ away: Bool) {
        guard away != self.away else { return }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.25)) { self.away = away }
    }
}

struct ScrollTrail: Equatable {
    private(set) var away = false
    /// The furthest the page has been against the direction that would change something, nil before it has been anywhere.
    private var turned: Double?
    private var last = Double.infinity

    /// Where the page is and the places it starts and ends at, without the room that bars take at its edges: they come
    /// and go with the tabs, which would otherwise look like scrolling. A page that is laid out anew, such as when the
    /// device turns, moves without scrolling.
    mutating func pass(_ spot: Double, from top: Double, to end: Double, scrolling: Bool) {
        let place = min(spot, end), steady = 28.0
        // A list learns its real length on the way, and one that got shorter takes a page at its end along.
        if end < last, spot >= end { turned = place }
        last = end
        // Tabs in the page's own head leave a gap there unless the page has moved on by more than their height, and
        // the page gets that much shorter without them.
        guard place > top + (away ? 12 : 120), end - top > (away ? 200 : 320) else { away = false; turned = place; return }
        guard scrolling else { turned = place; return }
        let far = away ? max(turned ?? place, place) : min(turned ?? place, place)
        turned = far
        if abs(place - far) > steady { away.toggle(); turned = place }
    }
}

private struct TabRoomKey: EnvironmentKey { static let defaultValue: TabRoom? = nil }
extension EnvironmentValues {
    var tabRoom: TabRoom? {
        get { self[TabRoomKey.self] }
        set { self[TabRoomKey.self] = newValue }
    }
}

extension View {
    /// Lets a tab's page decide with its scrolling whether the tabs show, as long as it is the one in front.
    @ViewBuilder func givesTabsRoom(_ front: Bool = true) -> some View {
        #if ABS_SDK_18
        if #available(iOS 18, *) { modifier(TabRoomScroll(front: front)) } else { self }
        #else
        self
        #endif
    }
    @ViewBuilder func tabsGiveRoom(_ room: TabRoom) -> some View {
        #if ABS_SDK_18
        if #available(iOS 18, *), UIDevice.current.userInterfaceIdiom == .phone { modifier(TabBarRoom(room: room)) } else { self }
        #else
        self
        #endif
    }
}

struct TabsInRoom<Tabs: View>: View {
    private let tabs: Tabs
    @ObservedObject private var room: TabRoom
    init(room: TabRoom?, @ViewBuilder tabs: () -> Tabs) { self.room = room ?? TabRoom(); self.tabs = tabs() }
    var body: some View {
        if !room.away { tabs.transition(.move(edge: .top).combined(with: .opacity)) }
    }
}

#if ABS_SDK_18
@available(iOS 18, *) private struct TabRoomScroll: ViewModifier {
    @Environment(\.tabRoom) private var room
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl
    let front: Bool
    @State private var trail = ScrollTrail()
    @State private var scrolling = false
    private struct Spot: Equatable { let place: Double; let top: Double; let end: Double }

    func body(content: Content) -> some View {
        content.onScrollGeometryChange(for: Spot.self) { page in
            .init(place: page.contentOffset.y, top: -page.contentInsets.top, end: page.contentSize.height - max(page.containerSize.height, page.visibleRect.height))
        } action: { _, spot in
            guard front else { return }
            let before = trail.away
            trail.pass(spot.place, from: spot.top, to: spot.end, scrolling: scrolling)
            // Only news counts: a page that another one covers still hears about the room the bars take.
            if trail.away != before { room?.set(trail.away && !assisted) }
        }
        .onScrollPhaseChange { _, phase in scrolling = phase.isScrolling }
        .onChange(of: front) { start() }
        .onChange(of: assisted) { start() }
        .onAppear { start() }
        // The page shown next may have nothing to scroll, and so no way to ask for the tabs.
        .onDisappear { if trail.away { room?.set(false) } }
    }
    // Without a finger on the page there is no scrolling back to the tabs.
    private var assisted: Bool { voiceOver || switchControl }
    private func start() {
        let waited = trail.away
        trail = ScrollTrail()
        if front || waited { room?.set(false) }
    }
}

@available(iOS 18, *) private struct TabBarRoom: ViewModifier {
    @ObservedObject var room: TabRoom
    func body(content: Content) -> some View { content.toolbarVisibility(room.away ? .hidden : .automatic, for: .tabBar) }
}
#endif
