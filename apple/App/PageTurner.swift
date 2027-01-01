import UIKit
import WebKit

enum PageMotion: String, CaseIterable, Identifiable {
    case slide, curl, fade, scroll
    var id: String { rawValue }
}

/// Holds the web view that draws a book and turns its pages. A picture of the page on show moves while the web view
/// already has the next one, so a turn follows the finger exactly and the page it lands on is the real one.
@MainActor final class PageTurner: UIView, UIGestureRecognizerDelegate {
    struct Look: Equatable {
        var motion = PageMotion.slide
        var page: UInt32 = 0xffffff
        var dark = false
        var rightToLeft = false
        /// Two facing pages are on show.
        var paired = false
    }
    struct Book {
        /// Shows the next or previous page and says whether there is one.
        let peek: (Bool) async -> Bool
        /// Ends a turn that began with `peek`: the page stays, or the one before it comes back.
        let settle: (Bool) async -> Void
        /// A finger moved the page.
        let handled: () -> Void
    }
    var look = Look() { didSet { if look != oldValue { dress() } } }
    /// Selected text belongs to the finger, not the page.
    var selecting = false
    private let web: WKWebView
    private let book: Book
    private let over = UIView()
    private let picture = UIImageView()
    private let shade = UIView()
    private var flip: PageFlipView?
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
    private var waiting: [Bool] = []
    private var link: CADisplayLink?
    private var turn: Turn?

    private struct Turn {
        let id = UUID()
        let forward: Bool
        let motion: PageMotion
        var amount = 0.0
        /// Where the finger went down and how high it is now, while it holds the page.
        var finger: CGPoint?
        var spring: PageSpring?
        /// The web view has the other page.
        var shown = false
        /// There is no page that way, so this one only gives a little.
        var stuck = false
    }

    init(web: WKWebView, book: Book) {
        self.web = web; self.book = book
        super.init(frame: .zero)
        clipsToBounds = true
        web.frame = bounds; web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        over.isUserInteractionEnabled = false; over.isHidden = true; over.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        picture.frame = over.bounds; picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shade.backgroundColor = .black; shade.isUserInteractionEnabled = false; shade.isHidden = true; shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(web); addSubview(shade); addSubview(over); over.addSubview(picture)
        pan.delegate = self; pan.maximumNumberOfTouches = 1
        addGestureRecognizer(pan)
        web.scrollView.panGestureRecognizer.addTarget(self, action: #selector(scrolled(_:)))
        dress()
    }
    required init?(coder: NSCoder) { nil }

    /// The page under the picture shows at its edge, so both keep the same colour and a shadow between them.
    private func dress() {
        backgroundColor = UIColor(hex: look.page); web.backgroundColor = backgroundColor
        for view in [over, web] as [UIView] { view.layer.shadowColor = UIColor.black.cgColor; view.layer.shadowRadius = 12; view.layer.shadowOffset = .zero }
        web.scrollView.isScrollEnabled = look.motion == .scroll
        web.scrollView.showsVerticalScrollIndicator = false; web.scrollView.showsHorizontalScrollIndicator = false
        if look.motion == .curl, flip == nil, let view = PageFlipView.make() {
            view.frame = bounds; view.autoresizingMask = [.flexibleWidth, .flexibleHeight]; view.isHidden = true
            insertSubview(view, aboveSubview: web); flip = view
        }
    }
    private var motion: PageMotion { UIAccessibility.isReduceMotionEnabled && look.motion != .scroll ? .fade : look.motion == .curl && flip == nil ? .slide : look.motion }

    // MARK: Turning

    func turn(_ forward: Bool) {
        if look.motion == .scroll { scrollPage(forward); return }
        if let turn, turn.spring == nil || !turn.shown && !turn.stuck { if waiting.count < 3 { waiting.append(forward) }; return }
        begin(forward)
    }
    /// The web view hears about one turn at a time, in the order they were asked for.
    private func enqueue(_ work: @escaping () async -> Void) {
        let before = last
        last = Task { await before?.value; await work() }
    }
    private var last: Task<Void, Never>?
    private func begin(_ forward: Bool, finger: CGPoint? = nil) {
        let kept = finish(), next = Turn(forward: forward, motion: motion, finger: finger)
        turn = next
        cover(kept: kept)
        if next.motion == .slide, forward, finger == nil { release(1, velocity: 2.6) }
        enqueue { [self] in
            let found = await book.peek(forward)
            if !found, turn?.id == next.id { stop() }
            let arrived = found && turn?.id == next.id ? await arrive(next) : false
            let passed = passed.remove(next.id) != nil
            if found, !arrived { await book.settle(passed) }
        }
    }
    /// Turns that were on their way when another took over before their page was there.
    private var passed: Set<UUID> = []
    /// Whether the turn is still on, and settles itself once it lands.
    private func arrive(_ begun: Turn) async -> Bool {
        if begun.motion == .curl {
            guard let image = try? await web.takeSnapshot(configuration: nil), turn?.id == begun.id, let flip, let from = picture.image,
                  let old = flip.texture(from), let new = flip.texture(image) else { return fallBack(begun) }
            // The leaf is bound in the middle of two facing pages, and at the edge the text starts from on a single one.
            let leftward = look.paired ? begun.forward == look.rightToLeft : look.rightToLeft
            flip.leaf = .init(face: look.paired || begun.forward ? old : new, beneath: look.paired || begun.forward ? new : old,
                              hinge: look.paired ? bounds.midX : look.rightToLeft ? bounds.maxX : 0, leftward: leftward, printed: look.paired,
                              paper: UIColor(hex: look.page), dark: look.dark, width: look.paired ? bounds.width / 2 : bounds.width)
            flip.grab = begun.finger?.y ?? bounds.height * 0.72
        }
        guard var current = turn, current.id == begun.id else { return false }
        current.shown = true
        turn = current
        if begun.motion == .fade { fade(); return true }
        present()
        if begun.motion == .curl { flip?.isHidden = false; flip?.draw(); over.isHidden = true }
        if current.finger == nil, current.spring == nil { release(1, velocity: begun.motion == .curl ? 2.4 : 2.6) }
        // Pages asked for in quick succession do not wait for one another to land.
        if turn?.spring?.target == 1, let next = waiting.first { let rest = waiting.dropFirst(); begin(next); waiting = Array(rest) }
        return true
    }
    /// A page that cannot be drawn as paper still turns.
    private func fallBack(_ begun: Turn) -> Bool {
        guard turn?.id == begun.id else { return false }
        turn?.shown = true
        fade()
        return true
    }
    private func stop() {
        turn?.stuck = true
        guard turn?.finger == nil else { return }
        let given = min(turn?.amount ?? 0, 0.12)
        turn?.spring = PageSpring(value: given, velocity: given > 0 ? 0 : 1.2, target: 0, stiffness: 20)
        run()
    }
    private func fade() {
        guard let id = turn?.id else { return }
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { self.over.alpha = 0 } completion: { [weak self] _ in
            if self?.turn?.id == id { self?.land(true) }
        }
    }

    /// Carries the page on from where it was let go.
    private func release(_ target: Double, velocity: Double) {
        guard let current = turn else { return }
        turn?.finger = nil
        turn?.spring = PageSpring(value: current.amount, velocity: max(-8, min(8, velocity)), target: target, stiffness: current.motion == .curl ? 13 : 17)
        run()
    }
    private func run() {
        guard link == nil else { return }
        let link = CADisplayLink(target: DisplayTarget { [weak self] in self?.step($0) }, selector: #selector(DisplayTarget.fire(_:)))
        if #available(iOS 15, *) { link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120) }
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    private func step(_ link: CADisplayLink) {
        guard var current = turn, var spring = current.spring else { self.link?.invalidate(); self.link = nil; return }
        // A page that is not there yet may not be uncovered further than the margin, which looks the same on both.
        if !current.shown, !current.stuck, spring.target == 1, spring.value >= 0.05 { return }
        spring.step(min(0.05, max(0.001, link.targetTimestamp - link.timestamp)))
        current.spring = spring; current.amount = min(1, max(0, spring.value))
        turn = current
        if spring.settled { land(spring.target == 1) } else { present() }
    }

    private func present() {
        guard let turn else { return }
        let width = bounds.width, leftward: CGFloat = turn.forward == look.rightToLeft ? 1 : -1
        switch turn.motion {
        case .curl where !turn.stuck:
            flip?.amount = look.paired || turn.forward ? turn.amount : 1 - turn.amount
            flip?.setNeedsDisplay()
        default:
            let amount = CGFloat(turn.amount)
            if turn.forward || turn.stuck {
                over.transform = CGAffineTransform(translationX: leftward * width * amount, y: 0)
                over.layer.shadowOpacity = amount > 0 ? 0.22 : 0
                shade.isHidden = turn.stuck; shade.transform = .identity; shade.alpha = 0.1 * (1 - amount)
            } else if turn.shown {
                insertSubview(over, belowSubview: web)
                web.transform = CGAffineTransform(translationX: -leftward * width * (1 - amount), y: 0)
                web.layer.shadowOpacity = 0.22
            }
        }
    }

    private func cover(kept: Bool = false) {
        over.layer.removeAllAnimations(); jumping = nil
        if !kept { picture.image = UIGraphicsImageRenderer(bounds: bounds).image { _ in web.drawHierarchy(in: bounds, afterScreenUpdates: false) } }
        over.frame = bounds; over.alpha = 1; over.isHidden = false
        over.layer.shadowPath = UIBezierPath(rect: over.bounds).cgPath; web.layer.shadowPath = over.layer.shadowPath
    }
    private func uncover() {
        over.isHidden = true; over.transform = .identity; over.layer.shadowOpacity = 0; over.layer.removeAllAnimations()
        shade.isHidden = true; web.transform = .identity; web.layer.shadowOpacity = 0
        bringSubviewToFront(over)
        flip?.isHidden = true; flip?.leaf = nil
    }
    private func land(_ turned: Bool) {
        guard let current = turn else { return }
        turn = nil
        link?.invalidate(); link = nil
        if turned || !current.shown { uncover() }
        enqueue { [self] in
            if current.shown { await book.settle(turned) }
            // The page that stays is still covered by its own picture while the web view goes back to it.
            if turn == nil, current.shown, !turned { uncover() }
            if turn == nil, !waiting.isEmpty { begin(waiting.removeFirst()) }
        }
    }
    /// Ends a turn at once, where it was heading, and says whether the picture still shows the page that stays.
    @discardableResult private func finish() -> Bool {
        guard let current = turn else { return false }
        let turned = current.shown && (current.motion == .fade || current.spring?.target == 1)
        if !current.shown, !current.stuck, current.spring?.target == 1 { passed.insert(current.id) }
        waiting = []
        land(turned)
        uncover()
        return !turned
    }

    /// The display link would outlive a page that leaves the display in the middle of a turn.
    override func willMove(toWindow window: UIWindow?) {
        super.willMove(toWindow: window)
        if window == nil { waiting = []; finish() }
    }

    /// Shows a page somewhere else in the book, which is no neighbour to slide to.
    func jump(_ move: @escaping () async -> Void) {
        cover(kept: finish())
        let id = UUID(); jumping = id
        enqueue { [self] in
            await move()
            guard jumping == id, turn == nil else { return }
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { self.over.alpha = 0 } completion: { [weak self] _ in
                if self?.jumping == id, self?.turn == nil { self?.uncover() }
            }
        }
    }
    private var jumping: UUID?

    // MARK: Fingers

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pan else { return super.gestureRecognizerShouldBegin(gesture) }
        let speed = pan.velocity(in: self)
        return look.motion != .scroll && !selecting && abs(speed.x) > abs(speed.y) * 1.2
    }
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { !(other is UILongPressGestureRecognizer) }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        let moved = gesture.translation(in: self), place = gesture.location(in: self)
        switch gesture.state {
        case .began:
            let forward = (moved.x != 0 ? moved.x : gesture.velocity(in: self).x) < 0
            book.handled()
            begin(forward != look.rightToLeft, finger: place)
            if turn?.motion == .fade { turn?.finger = nil }
        case .changed:
            guard var current = turn, let start = current.finger else { return }
            let toward: CGFloat = current.forward == look.rightToLeft ? 1 : -1, travel = toward * (place.x - start.x) / max(bounds.width, 1)
            let limit = current.stuck ? 0.12 : current.shown ? 1 : 0.07
            current.amount = current.stuck ? Double(0.12 * (1 - 1 / (max(0, travel) * 2 + 1))) : min(limit, max(0, Double(travel) * (current.motion == .curl && !look.paired ? 0.5 : 1)))
            turn = current
            if current.motion == .curl { flip?.grab = place.y }
            present()
        case .ended, .cancelled, .failed:
            guard let current = turn, current.finger != nil else { return }
            if current.stuck { turn?.finger = nil; stop(); return }
            let toward: CGFloat = current.forward == look.rightToLeft ? 1 : -1, reach = current.motion == .curl && !look.paired ? 2.0 : 1.0
            let speed = Double(toward * gesture.velocity(in: self).x / max(bounds.width, 1)) / reach
            let turns = gesture.state == .ended && current.amount + speed * 0.22 > (current.motion == .curl ? 0.28 : 0.4)
            release(turns ? 1 : 0, velocity: speed)
        default: break
        }
    }

    // MARK: Scrolling

    @objc private func scrolled(_ gesture: UIPanGestureRecognizer) { if gesture.state == .began, look.motion == .scroll { book.handled() } }
    private func scrollPage(_ forward: Bool) {
        let scroll = web.scrollView, most = max(0, scroll.contentSize.height - scroll.bounds.height)
        let target = min(most, max(0, scroll.contentOffset.y + (forward ? 1 : -1) * scroll.bounds.height * 0.82))
        scroll.setContentOffset(CGPoint(x: 0, y: target), animated: !UIAccessibility.isReduceMotionEnabled)
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        switch direction {
        case .left, .next: turn(!look.rightToLeft || direction == .next)
        case .right, .previous: turn(look.rightToLeft && direction == .right)
        default: return false
        }
        return true
    }
}

/// Keeps a display link from holding on to the view it moves.
private final class DisplayTarget: NSObject {
    private let action: (CADisplayLink) -> Void
    init(_ action: @escaping (CADisplayLink) -> Void) { self.action = action }
    @objc func fire(_ link: CADisplayLink) { action(link) }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }
}
