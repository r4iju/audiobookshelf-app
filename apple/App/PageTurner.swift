import Metal
import UIKit
import WebKit

enum PageMotion: String, CaseIterable, Identifiable {
    case curl, slide, fade, scroll
    var id: String { rawValue }
}

/// Holds the web view that draws a book and turns its pages. A picture of the page on show moves while the web view
/// already has the next one, so a turn follows the finger exactly and the page it lands on is the real one.
@MainActor final class PageTurner: UIView, UIGestureRecognizerDelegate {
    struct Look: Equatable {
        var motion = PageMotion.curl
        var page: UInt32 = 0xffffff
        var dark = false
        var rightToLeft = false
        /// Two facing pages are on show.
        var paired = false
    }
    struct Book {
        /// Whether the book is known to go no further that way.
        let ends: (Bool) -> Bool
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
    /// Leaves that were let go and still have to land while the next one is already on its way, oldest first.
    private var falling: [Turn] = []
    private var size = CGSize.zero

    private struct Turn {
        let id = UUID()
        let forward: Bool
        let motion: PageMotion
        var amount = 0.0
        /// Where the finger went down, or for a leaf where it is now, while it holds the page.
        var finger: CGPoint?
        var spring: PageSpring?
        /// The web view has the other page.
        var shown = false
        /// There is no page that way, so this one only gives a little.
        var stuck = false
        var leaf = Leaf()
    }
    /// What only a turn of paper needs to know.
    private struct Leaf {
        /// The page that was on show and the one that comes, once there is a picture of it.
        var old: MTLTexture?
        var new: MTLTexture?
        /// How far the new page has come into view on paper that was blank until then.
        var known = 0.0
        /// The height at which the edge is held, and how far that point has been lifted since.
        var grab = 0.0
        var rise = 0.0
        /// How freely its corner leads and lifts off: 1 as long as nobody holds the edge, as after a tap.
        var loose = 0.0
        /// A page taken by its middle comes to the finger first: how far it has to go, and the share of that still left.
        var behind = (amount: 0.0, rise: 0.0)
        /// Where the finger went down on it, which undoes the turn when it comes back there. Nil for a leaf caught in the air.
        var taken: CGFloat?
        var catching = PageSpring(value: 0, velocity: 0, target: 0, stiffness: 24)
        /// Where it was let go, so that its lift can fade out on the way down.
        var parted = (amount: 0.0, rise: 0.0)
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
            view.frame = bounds; view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            insertSubview(view, aboveSubview: web); flip = view
        }
    }
    private var motion: PageMotion { UIAccessibility.isReduceMotionEnabled && look.motion != .scroll ? .fade : look.motion == .curl && flip == nil ? .slide : look.motion }

    /// A picture of a page does not fit a display that has turned or changed size.
    override func layoutSubviews() {
        super.layoutSubviews()
        if size != bounds.size { size = bounds.size; waiting = []; finish() }
    }

    // MARK: Turning

    func turn(_ forward: Bool) {
        if look.motion == .scroll { scrollPage(forward); return }
        if let turn, turn.shown, let spring = turn.spring, reverses(turn, forward) {
            waiting = []; release(1 - spring.target, velocity: spring.velocity)
            return
        }
        if jumping != nil || turn.map({ $0.spring == nil || !$0.shown && !$0.stuck }) == true { if waiting.count < 3 { waiting.append(forward) }; return }
        begin(forward)
    }
    /// The web view hears about one turn at a time, in the order they were asked for.
    private func enqueue(_ work: @escaping () async -> Void) {
        let before = last
        last = Task { await before?.value; await work() }
    }
    private var last: Task<Void, Never>?
    private func begin(_ forward: Bool, finger: CGPoint? = nil) {
        let ends = book.ends(forward)
        // Before the first page there is no leaf to bring back, so the page itself gives a little.
        let motion = motion == .curl && ends && !forward && !look.paired ? .slide : motion
        var next = Turn(forward: forward, motion: motion, finger: finger)
        if motion == .curl, let flip {
            // The last of a jump may still be fading over the page.
            if turn == nil { uncover() }
            next.stuck = ends
            next.leaf.old = letFall(before: forward) ?? (finish() ?? staying)?.leaf.old ?? flip.picture(of: web)
            next.leaf.grab = finger.map { Double($0.y) } ?? Double(bounds.height) * 0.9
            if let finger { next.leaf.taken = down.x; next.leaf.behind.amount = -reach(finger, of: next); next.leaf.catching.value = 1 } else { next.leaf.loose = 1 }
            turn = next
            present()
            if finger == nil { release(1, velocity: 1.8) } else { run() }
        } else {
            cover()
            turn = next
            if motion == .slide, forward, finger == nil { release(1, velocity: 2.6) }
        }
        enqueue { [self] in
            let found = await book.peek(forward)
            if turn?.id == next.id { if found { turn?.stuck = false } else { stop() } }
            let arrived = found && turn?.id == next.id ? await arrive(next) : false
            let passed = passed.remove(next.id) != nil
            if found, !arrived { await book.settle(passed) }
        }
    }
    /// Turns that were on their way when another took over before their page was there.
    private var passed: Set<UUID> = []
    /// A leaf on its way down lands by itself once the next one is taken, whose face is the page the first uncovered.
    private func letFall(before forward: Bool) -> MTLTexture? {
        guard let current = turn, current.motion == .curl, current.shown, current.forward == forward, current.spring?.target == 1, let page = current.leaf.new else { return nil }
        falling.append(current); turn = nil
        enqueue { [self] in await book.settle(true) }
        return page
    }
    /// Whether the turn is still on, and settles itself once it lands.
    private func arrive(_ begun: Turn) async -> Bool {
        var page: MTLTexture?
        // Without a picture the paper stays blank until it lands.
        if begun.motion == .curl, let flip, let image = try? await web.takeSnapshot(configuration: nil) { page = await flip.picture(of: image) }
        guard var current = turn, current.id == begun.id else { return false }
        current.shown = true; current.leaf.new = page
        turn = current
        if begun.motion == .fade { fade(); return true }
        present()
        if current.motion != .curl, current.finger == nil, current.spring == nil { release(1, velocity: 2.6) } else { run() }
        // Pages asked for in quick succession do not wait for one another to land.
        if turn?.spring?.target == 1, let next = waiting.first { let rest = waiting.dropFirst(); begin(next); waiting = Array(rest) }
        return true
    }
    private func stop() {
        turn?.stuck = true
        guard let current = turn, current.finger == nil else { return }
        if current.motion == .curl { release(0, velocity: 0); return }
        let given = min(current.amount, 0.12)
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
        guard var current = turn else { return }
        current.finger = nil
        current.leaf.parted = (current.amount, current.leaf.rise)
        current.spring = PageSpring(value: current.amount, velocity: max(-8, min(8, velocity)), target: target, stiffness: current.motion == .curl ? 8 : 17, beyond: current.motion == .curl ? 0.1 : 0)
        turn = current
        run()
    }
    private func run() {
        guard link == nil else { return }
        let link = CADisplayLink(target: DisplayTarget { [weak self] in self?.step($0) }, selector: #selector(DisplayTarget.fire(_:)))
        if #available(iOS 15, *) { link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120) }
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    private func rest() { link?.invalidate(); link = nil }
    private func step(_ link: CADisplayLink) {
        let time = min(0.05, max(0.001, link.targetTimestamp - link.timestamp))
        falling = falling.compactMap { var leaf = $0; advance(&leaf, by: time); return leaf.spring?.settled == true ? nil : leaf }
        guard var current = turn else { rest(); return }
        advance(&current, by: time)
        turn = current
        if let spring = current.spring, spring.settled, falling.isEmpty, landed(current) { land(spring.target == 1); return }
        present()
        guard falling.isEmpty else { return }
        let still = current.spring.map { held(current) || $0.settled && !current.shown } ?? (current.leaf.catching.value < 0.001 && (current.leaf.new == nil || current.leaf.known == 1))
        if still { rest() }
    }
    /// A page that is not there yet may not be uncovered further than the margin, which looks the same on both.
    private func margin(_ turn: Turn) -> ClosedRange<Double>? {
        guard !turn.shown, turn.spring?.target == 1 else { return nil }
        return turn.motion == .curl ? 0.08...0.12 : turn.stuck ? nil : 0.05...1
    }
    private func held(_ turn: Turn) -> Bool { turn.spring.map { margin(turn)?.contains($0.value) ?? false } ?? false }
    /// A leaf can be down before the web view knows the page it uncovers.
    private func landed(_ turn: Turn) -> Bool {
        turn.motion != .curl || turn.stuck || turn.shown && (turn.spring?.target == 0 || turn.leaf.new == nil || turn.leaf.known == 1)
    }
    private func advance(_ turn: inout Turn, by time: Double) {
        if turn.leaf.new != nil { turn.leaf.known = min(1, turn.leaf.known + time / 0.1) }
        guard var spring = turn.spring else {
            if let finger = turn.finger, turn.motion == .curl { turn.leaf.catching.step(time); follow(finger, &turn) }
            return
        }
        if held(turn) { return }
        let margin = margin(turn), past = spring.value
        if !spring.settled { spring.step(time) }
        if let margin, past < margin.lowerBound { spring.value = min(spring.value, margin.lowerBound) }
        turn.spring = spring; turn.amount = min(1, max(0, spring.value))
        let (from, rise) = turn.leaf.parted
        turn.leaf.rise = rise * min(1, abs(spring.target - turn.amount) / max(0.001, abs(spring.target - from)))
    }

    private func present() {
        guard let turn else { return }
        if turn.motion == .curl { flip?.show((falling + [turn]).map(drawn), on: sheet(turn)); return }
        let width = bounds.width, leftward: CGFloat = turn.forward == look.rightToLeft ? 1 : -1, amount = CGFloat(turn.amount)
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

    /// Ends the turn that is on and puts a picture of the page on show over the web view.
    private func cover() {
        let kept = (finish() ?? staying).map { $0.motion != .curl } ?? false
        over.layer.removeAllAnimations()
        if !kept { picture.image = UIGraphicsImageRenderer(bounds: bounds).image { _ in web.drawHierarchy(in: bounds, afterScreenUpdates: false) } }
        over.frame = bounds; over.alpha = 1; over.isHidden = false
        over.layer.shadowPath = UIBezierPath(rect: over.bounds).cgPath; web.layer.shadowPath = over.layer.shadowPath
    }
    private func uncover() {
        over.isHidden = true; over.transform = .identity; over.layer.shadowOpacity = 0; over.layer.removeAllAnimations()
        shade.isHidden = true; web.transform = .identity; web.layer.shadowOpacity = 0
        bringSubviewToFront(over)
        flip?.hide()
    }
    private func land(_ turned: Bool) {
        guard let current = turn else { return }
        turn = nil; falling = []; staying = current.shown && !turned ? current : nil
        rest()
        if turned || !current.shown { uncover() }
        enqueue { [self] in
            if current.shown { await book.settle(turned) }
            if staying?.id == current.id { staying = nil }
            // The page that stays is still covered by its own picture while the web view goes back to it.
            if turn == nil, current.shown, !turned { uncover() }
            goOn()
        }
    }
    /// A turn that was taken back, until the web view shows the page it came from again.
    private var staying: Turn?
    private func goOn() { if turn == nil, jumping == nil, !waiting.isEmpty { begin(waiting.removeFirst()) } }
    /// Ends a turn at once, where it was heading, and returns it if its own picture still shows the page that stays.
    @discardableResult private func finish() -> Turn? {
        guard let current = turn else { return nil }
        let turned = current.shown && (current.motion == .fade || current.spring?.target == 1)
        if !current.shown, !current.stuck, current.spring?.target == 1 { passed.insert(current.id) }
        waiting = []
        land(turned)
        uncover()
        return turned ? nil : current
    }

    /// The display link would outlive a page that leaves the display in the middle of a turn.
    override func willMove(toWindow window: UIWindow?) {
        super.willMove(toWindow: window)
        if window == nil { waiting = []; finish() }
    }

    /// Shows a page somewhere else in the book, which is no neighbour to slide to.
    func jump(_ move: @escaping () async -> Void) {
        cover()
        waiting = []
        let id = UUID(); jumping = id
        enqueue { [self] in
            await move()
            guard jumping == id else { return }
            jumping = nil
            guard waiting.isEmpty else { uncover(); goOn(); return }
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { self.over.alpha = 0 } completion: { [weak self] done in
                if done, self?.jumping == nil, self?.turn == nil { self?.uncover() }
            }
        }
    }
    /// The jump whose page is not there yet. Turning on from the page it leaves would lead nowhere.
    private var jumping: UUID?

    // MARK: Paper

    /// Leaves are bound in the middle of two facing pages, and at the edge the text starts from on a single one.
    private func sheet(_ turn: Turn) -> PageCurlRenderer.Sheet {
        let paired = look.paired, page = look.page
        func channel(_ shift: UInt32) -> Float { Float(page >> shift & 0xff) / 255 }
        return .init(size: SIMD2(Double(bounds.width), Double(bounds.height)), hinge: Double(paired ? bounds.midX : look.rightToLeft ? bounds.maxX : 0),
                     leftward: paired ? turn.forward == look.rightToLeft : look.rightToLeft, width: Double(paired ? bounds.width / 2 : bounds.width),
                     printed: paired, returning: returns(turn), paper: SIMD3(channel(16), channel(8), channel(0)), dark: look.dark)
    }
    /// The page before a lone one comes back over it, from where it was turned to.
    private func returns(_ turn: Turn) -> Bool { !turn.forward && !look.paired }
    private func drawn(_ turn: Turn) -> PageCurlRenderer.Leaf {
        let sheet = sheet(turn), leaf = turn.leaf, width = sheet.width, height = sheet.size.y
        let over = returns(turn) ? 1 - turn.amount : turn.amount, lead = height > 0 ? min(1, max(-1, leaf.grab / height * 2 - 1)) : 0
        // The lead would lift the edge away from the finger, so the finger holds it that much nearer to the corner.
        let sway = lead * (0.14 + 0.28 * leaf.loose) * 4 * over * (1 - over) * width, grab = min(height, max(0, leaf.grab + sway))
        let edge = leaf.grab + (grab - sway - leaf.grab) * leaf.loose - leaf.rise
        let curl = PageCurl(width: width, height: height, grab: grab, to: SIMD2(width * (1 - 2 * over), edge)), known = Float(leaf.known)
        return returns(turn) ? .init(face: leaf.new, beneath: leaf.old, faceKnown: known, curl: curl) : .init(face: leaf.old, beneath: leaf.new, beneathKnown: known, curl: curl)
    }
    /// How far over a leaf is when the finger there holds its edge. A page that comes back is held by its bend, which
    /// starts at the finger and has brought the whole page back when it gets to the other side.
    private func reach(_ finger: CGPoint, of turn: Turn) -> Double {
        let sheet = sheet(turn), across = (sheet.leftward ? -1 : 1) * (Double(finger.x) - sheet.hinge), width = max(1, sheet.width)
        let amount = (returns(turn) ? 2 * width - PageCurl.pull(bendingAt: across, width: width) : width - across) / (2 * width)
        // With no page that way the paper pulls back harder the further it is lifted.
        return turn.stuck ? 0.12 * (1 - 1 / (max(0, amount) * 4 + 1)) : min(1, max(0, amount))
    }
    private func follow(_ finger: CGPoint, _ turn: inout Turn) {
        let behind = turn.leaf.behind, share = turn.leaf.catching.value
        turn.amount = min(1, max(0, reach(finger, of: turn) + behind.amount * share))
        turn.leaf.rise = turn.leaf.grab - Double(finger.y) + behind.rise * share
        turn.leaf.loose = min(turn.leaf.loose, share)
    }
    /// A leaf in the air that is on its way to the other side.
    private func reverses(_ turn: Turn, _ forward: Bool) -> Bool {
        turn.motion == .curl && turn.spring.map { ($0.target == 1) != (turn.forward == forward) } ?? false
    }
    /// A finger can take a leaf out of the air.
    private func grasp(_ finger: CGPoint, forward: Bool) -> Bool {
        guard var current = turn, !current.stuck, reverses(current, forward) else { return false }
        current.spring = nil; current.finger = finger
        current.leaf.behind = (current.amount - reach(finger, of: current), current.leaf.rise - (current.leaf.grab - Double(finger.y)))
        current.leaf.catching.value = 1; current.leaf.catching.velocity = 0; current.leaf.taken = nil
        turn = current; waiting = []
        run()
        return true
    }

    // MARK: Fingers

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pan else { return super.gestureRecognizerShouldBegin(gesture) }
        return look.motion != .scroll && !selecting && abs(way.dx) > abs(way.dy) * 1.2
    }
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gesture === pan, pan.numberOfTouches == 0 { down = touch.location(in: self) }
        return true
    }
    private var down = CGPoint.zero
    /// Where the finger is heading. The recognizer's own speed and distance can both still be zero when it has to begin.
    private var way: CGVector { let place = pan.location(in: self); return CGVector(dx: place.x - down.x, dy: place.y - down.y) }
    /// When the finger last moved. The recognizer remembers the speed of one that has come to rest since.
    private var moved = 0.0
    /// Which way a swipe goes that began before the page of a jump was there. It turns the page once it is complete.
    private var early: Bool?
    /// A finger that has moved the page is no tap, even back where it started: by then another page lies under it.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        !(other is UILongPressGestureRecognizer || other is UITapGestureRecognizer)
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        let place = gesture.location(in: self)
        switch gesture.state {
        case .began:
            moved = CACurrentMediaTime()
            let forward = (way.dx < 0) != look.rightToLeft
            book.handled()
            if jumping != nil { early = forward; return }
            if grasp(place, forward: forward) { return }
            begin(forward, finger: place)
            if turn?.motion == .fade { turn?.finger = nil }
        case .changed:
            moved = CACurrentMediaTime()
            guard var current = turn, let start = current.finger else { return }
            if current.motion == .curl {
                current.finger = place
                follow(place, &current)
            } else {
                let toward: CGFloat = current.forward == look.rightToLeft ? 1 : -1, travel = toward * (place.x - start.x) / max(bounds.width, 1)
                current.amount = current.stuck ? Double(0.12 * (1 - 1 / (max(0, travel) * 2 + 1))) : min(current.shown ? 1 : 0.07, max(0, Double(travel)))
            }
            turn = current
            present()
        case .ended, .cancelled, .failed:
            if let forward = early {
                early = nil
                if gesture.state == .ended, abs(way.dx) > 20, ((way.dx < 0) != look.rightToLeft) == forward { turn(forward) }
                return
            }
            guard let current = turn, current.finger != nil else { return }
            if current.stuck { turn?.finger = nil; stop(); return }
            let toward: CGFloat = current.forward == look.rightToLeft ? 1 : -1, speed = CACurrentMediaTime() - moved > 0.1 ? 0 : Double(toward * gesture.velocity(in: self).x), width = Double(max(bounds.width, 1))
            guard current.motion == .curl else {
                release(gesture.state == .ended && current.amount + speed / width * 0.22 > 0.4 ? 1 : 0, velocity: speed / width)
                return
            }
            // A page goes where it is thrown, and one at rest goes to the side it is nearer to.
            let lone = current.forward && !look.paired, undone = current.leaf.taken.map { toward * (place.x - $0) < 20 } ?? false
            let turns = gesture.state == .ended && (abs(speed) > 90 ? speed > 0 : !undone && current.amount > (lone ? 0.25 : 0.5))
            release(turns ? 1 : 0, velocity: speed / width / (lone ? 2 : 1))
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
