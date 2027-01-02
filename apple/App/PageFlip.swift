import MetalKit
import UIKit

/// Shows leaves of paper turning over the page.
final class PageFlipView: MTKView {
    private let renderer: PageCurlRenderer
    private var sheet: PageCurlRenderer.Sheet?
    private var leaves: [PageCurlRenderer.Leaf] = []
    private static let renderer = PageCurlRenderer(format: .bgra8Unorm)

    /// Nil where Metal is missing, and pages slide instead.
    static func make() -> PageFlipView? { renderer.map(PageFlipView.init) }
    private init(renderer: PageCurlRenderer) {
        self.renderer = renderer
        super.init(frame: .zero, device: renderer.device)
        colorPixelFormat = .bgra8Unorm; (layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        isOpaque = true; isPaused = true; enableSetNeedsDisplay = true; isUserInteractionEnabled = false; isHidden = true
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ leaves: [PageCurlRenderer.Leaf], on sheet: PageCurlRenderer.Sheet) {
        self.leaves = leaves; self.sheet = sheet
        guard isHidden else { setNeedsDisplay(); return }
        // The first frame has to reach the display together with the view, which would otherwise show its last turn.
        isHidden = false; presentsWithTransaction = true
        draw()
        presentsWithTransaction = false
    }
    func hide() { isHidden = true; leaves = [] }

    override func draw(_ rect: CGRect) {
        guard let sheet, !leaves.isEmpty, let drawable = currentDrawable, let pass = currentRenderPassDescriptor,
              let buffer = renderer.draw(leaves, on: sheet, scale: Double(contentScaleFactor), into: pass) else { return }
        guard presentsWithTransaction else { buffer.present(drawable); buffer.commit(); return }
        buffer.commit(); buffer.waitUntilScheduled(); drawable.present()
    }

    // MARK: Pictures

    /// What a view shows right now.
    func picture(of view: UIView) -> MTLTexture? {
        let scale = contentScaleFactor
        return Self.texture(Int((view.bounds.width * scale).rounded()), Int((view.bounds.height * scale).rounded()), device: renderer.device) { context, size in
            context.translateBy(x: 0, y: size.height); context.scaleBy(x: scale, y: -scale)
            UIGraphicsPushContext(context)
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
            UIGraphicsPopContext()
        }
    }
    /// A picture is millions of pixels to copy, so that happens away from the finger.
    func picture(of image: UIImage) async -> MTLTexture? {
        guard let source = image.cgImage else { return nil }
        let device = renderer.device
        return await Task.detached(priority: .userInitiated) {
            Self.texture(source.width, source.height, device: device) { context, size in
                context.interpolationQuality = .none
                context.draw(source, in: CGRect(origin: .zero, size: size))
            }
        }.value
    }
    private nonisolated static func texture(_ width: Int, _ height: Int, device: MTLDevice, draw: (CGContext, CGSize) -> Void) -> MTLTexture? {
        guard width > 0, height > 0, let colors = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colors,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        draw(context, CGSize(width: width, height: height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor), let data = context.data else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
        return texture
    }
}
