import SwiftUI

/// A picture from a book by itself, to look at closely. It closes like one in Photos: pull it away or tap the cross.
struct PictureViewer: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    let image: UIImage
    let caption: String
    @State private var bare = false
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PictureCanvas(image: image, caption: caption, tapped: { withAnimation { bare.toggle() } }, pulled: { presentation.wrappedValue.dismiss() }).ignoresSafeArea()
            if !bare || UIAccessibility.isVoiceOverRunning {
                VStack {
                    HStack {
                        Spacer()
                        Button { presentation.wrappedValue.dismiss() } label: { ReaderSymbol("xmark") }.foregroundColor(.white).nativeFloatingControl(background: Color(white: 0.2)).accessibilityLabel(l10n("Close"))
                    }
                    Spacer()
                    if !caption.isEmpty { Text(caption).font(.footnote).foregroundColor(.white).multilineTextAlignment(.center).lineLimit(4).padding(.horizontal, 16).padding(.vertical, 10).nativeFloatingControl(background: Color(white: 0.2)).accessibilityHidden(true) }
                }.padding(16)
            }
        }.statusBar(hidden: true).preferredColorScheme(.dark)
    }
}

private struct PictureCanvas: UIViewRepresentable {
    let image: UIImage
    let caption: String
    let tapped: () -> Void
    let pulled: () -> Void
    func makeUIView(context: Context) -> PictureScroll { PictureScroll(image: image, caption: caption, tapped: tapped, pulled: pulled) }
    func updateUIView(_ view: PictureScroll, context: Context) {}
}

private final class PictureScroll: UIScrollView, UIScrollViewDelegate {
    private let picture: UIImageView
    private let tapped: () -> Void
    private let pulled: () -> Void
    private var laidOut = CGSize.zero
    init(image: UIImage, caption: String, tapped: @escaping () -> Void, pulled: @escaping () -> Void) {
        picture = UIImageView(image: image); self.tapped = tapped; self.pulled = pulled
        super.init(frame: .zero)
        delegate = self; contentInsetAdjustmentBehavior = .never; alwaysBounceVertical = true
        showsVerticalScrollIndicator = false; showsHorizontalScrollIndicator = false
        picture.isAccessibilityElement = true; picture.accessibilityTraits = .image; picture.accessibilityLabel = caption.isEmpty ? nil : caption
        addSubview(picture)
        let double = UITapGestureRecognizer(target: self, action: #selector(zoomed(_:))), single = UITapGestureRecognizer(target: self, action: #selector(tap))
        double.numberOfTapsRequired = 2; single.require(toFail: double)
        addGestureRecognizer(double); addGestureRecognizer(single)
    }
    required init?(coder: NSCoder) { nil }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard laidOut != bounds.size, bounds.width > 0, let size = picture.image?.size, size.width > 0, size.height > 0 else { return }
        laidOut = bounds.size
        zoomScale = 1
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        picture.frame = CGRect(x: 0, y: 0, width: size.width * fit, height: size.height * fit)
        contentSize = picture.frame.size
        maximumZoomScale = max(4, 2 / fit)
        centre()
    }
    private func centre() {
        let x = max(0, (bounds.width - picture.frame.width) / 2), y = max(0, (bounds.height - picture.frame.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centre() }
    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        if zoomScale <= 1, abs(contentOffset.y + contentInset.top) > 90 { pulled() }
    }
    @objc private func tap() { tapped() }
    @objc private func zoomed(_ gesture: UITapGestureRecognizer) {
        if zoomScale > 1 { setZoomScale(1, animated: true); return }
        let spot = gesture.location(in: picture), size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
        zoom(to: CGRect(x: spot.x - size.width / 2, y: spot.y - size.height / 2, width: size.width, height: size.height), animated: true)
    }
}
