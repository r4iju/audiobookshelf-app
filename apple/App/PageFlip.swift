// A page bending over like paper. The shape of the leaf, its spring and its shading come from Sheafs
// (https://github.com/kad-air/sheafs), reduced to what two pictures of a web view need.
//
// MIT License
//
// Copyright (c) 2026 Sheafs contributors
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
import MetalKit
import UIKit

/// One leaf of `width`, bound at 0: flat up to `flat`, then around a cylinder of `radius`, then flat again on top of
/// itself. Paper does not stretch, so that path is always `width` long.
struct PageCurl: Equatable {
    var width: Double
    var flat: Double
    var radius: Double

    var edge: Double {
        guard radius > 0 else { return 2 * flat - width }
        let angle = (width - flat) / radius
        return angle <= .pi ? flat + radius * sin(angle) : flat - (width - flat - .pi * radius)
    }

    /// The leaf `amount` of the way over, from 0 (flat) to 1 (turned). Its free edge moves at a steady pace: first the
    /// bend travels to the spine, then it shrinks away as the leaf falls.
    static func solve(amount: Double, width: Double) -> PageCurl {
        let amount = min(1, max(0, amount)), target = width - 2 * width * amount
        let lift = 1 - smoothstep(0, 0.3, amount), radius = width * 0.17 * (1 + 0.5 * lift)
        guard amount > 0 else { return PageCurl(width: width, flat: width, radius: radius) }
        guard target >= .pi * radius - width else { return PageCurl(width: width, flat: 0, radius: max(0, (target + width) / .pi)) }
        var low = 0.0, high = width
        for _ in 0..<40 {
            let middle = (low + high) / 2
            if PageCurl(width: width, flat: middle, radius: radius).edge < target { low = middle } else { high = middle }
        }
        return PageCurl(width: width, flat: (low + high) / 2, radius: radius)
    }

    /// A corner leads the turn when the leaf is held near one, and never so far that the bound edge would lift.
    static func tilt(amount: Double, grab: Double, flat: Double, height: Double) -> Double {
        let lead = min(1, max(-1, (grab - 0.5) * 2)), farthest = max(grab, 1 - grab) * height
        guard farthest > 0, flat > 0 else { return 0 }
        let most = atan(flat / farthest)
        return min(most, max(-most, 0.22 * lead * (1 - amount)))
    }

    private static func smoothstep(_ from: Double, _ to: Double, _ x: Double) -> Double {
        let t = min(1, max(0, (x - from) / (to - from)))
        return t * t * (3 - 2 * t)
    }
}

/// Critically damped, since paper settling onto paper does not bounce, and exact at any frame rate.
struct PageSpring {
    var value: Double
    var velocity: Double
    let target: Double
    var stiffness = 14.0
    mutating func step(_ time: Double) {
        let offset = value - target, pull = velocity + stiffness * offset, decay = exp(-stiffness * time)
        value = target + (offset + pull * time) * decay
        velocity = (velocity - stiffness * pull * time) * decay
    }
    var settled: Bool { abs(value - target) < 0.0008 && abs(velocity) < 0.02 || target == 1 && value >= 1 || target == 0 && value <= 0 }
}

final class PageFlipView: MTKView {
    struct Leaf {
        /// Pictures of the whole screen: one with the face of the leaf on it, one with what it uncovers.
        let face: MTLTexture
        let beneath: MTLTexture
        /// Where the leaf is bound, and whether it lies to the left of that.
        let hinge: CGFloat
        let leftward: Bool
        /// One of two facing pages has the page it lands on printed on its back.
        let printed: Bool
        let paper: UIColor
        let dark: Bool
        var width: CGFloat
    }
    var leaf: Leaf?
    var amount = 0.0
    var grab: CGFloat = 0
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState

    /// Nil where Metal is missing, and pages slide instead.
    static func make() -> PageFlipView? {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let pipeline = pipeline(device) else { return nil }
        return PageFlipView(device: device, queue: queue, pipeline: pipeline)
    }
    private init(device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState) {
        self.queue = queue; self.pipeline = pipeline
        super.init(frame: .zero, device: device)
        colorPixelFormat = .bgra8Unorm; (layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        isOpaque = true; isPaused = true; enableSetNeedsDisplay = true; isUserInteractionEnabled = false
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static var compiled: MTLRenderPipelineState?
    /// Compiled on the device, so building the app needs no Metal toolchain.
    private static func pipeline(_ device: MTLDevice) -> MTLRenderPipelineState? {
        if let compiled { return compiled }
        guard let library = try? device.makeLibrary(source: shader, options: nil) else { assertionFailure("The page shader does not compile"); return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "pageVertex"); descriptor.fragmentFunction = library.makeFunction(name: "pageFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        compiled = try? device.makeRenderPipelineState(descriptor: descriptor)
        return compiled
    }

    func texture(_ image: UIImage) -> MTLTexture? {
        guard let source = image.cgImage else { return nil }
        let width = source.width, height = source.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device?.makeTexture(descriptor: descriptor), let data = context.data else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
        return texture
    }

    /// Floats in the order of `Turn` in the shader.
    private struct Uniforms {
        var viewWidth: Float, viewHeight: Float, scale: Float, width: Float, hinge: Float, side: Float
        var flat: Float, radius: Float, tilt: Float, grab: Float, printed: Float, dark: Float, red: Float, green: Float, blue: Float
    }

    override func draw(_ rect: CGRect) {
        guard let leaf, let drawable = currentDrawable, let pass = currentRenderPassDescriptor, let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let curl = PageCurl.solve(amount: amount, width: Double(leaf.width)), height = Double(bounds.height)
        var red: CGFloat = 1, green: CGFloat = 1, blue: CGFloat = 1, alpha: CGFloat = 1
        leaf.paper.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        var uniforms = Uniforms(
            viewWidth: Float(bounds.width), viewHeight: Float(height), scale: Float(contentScaleFactor), width: Float(leaf.width), hinge: Float(leaf.hinge), side: leaf.leftward ? -1 : 1,
            flat: Float(curl.flat), radius: Float(curl.radius), tilt: Float(PageCurl.tilt(amount: amount, grab: height > 0 ? Double(grab) / height : 0.5, flat: curl.flat, height: height)), grab: Float(grab),
            printed: leaf.printed ? 1 : 0, dark: leaf.dark ? 1 : 0, red: Float(red), green: Float(green), blue: Float(blue))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(leaf.face, index: 0); encoder.setFragmentTexture(leaf.beneath, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable); buffer.commit()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Turn { float viewWidth, viewHeight, scale, width, hinge, side, flat, radius, tilt, grab, printed, dark, red, green, blue; };

    vertex float4 pageVertex(uint id [[vertex_id]]) { return float4(id == 2 ? 3.0 : -1.0, id == 1 ? 3.0 : -1.0, 0, 1); }

    constexpr sampler pages(address::clamp_to_edge, filter::linear);

    // `across` runs from the spine to the free edge, whichever side the leaf is on.
    static half3 page(texture2d<half> picture, float across, float y, float side, constant Turn &u) {
        return picture.sample(pages, float2((u.hinge + side * across) / u.viewWidth, y / u.viewHeight)).rgb;
    }
    static half3 front(texture2d<half> face, float2 s, constant Turn &u) { return page(face, s.x, s.y, u.side, u); }
    // A lone page is printed on one side, so its back is paper with the front showing through.
    static half3 back(texture2d<half> face, texture2d<half> beneath, float2 s, constant Turn &u) {
        if (u.printed > 0.5) return page(beneath, s.x, s.y, -u.side, u);
        return mix(half3(u.red, u.green, u.blue), front(face, s, u), half(0.11));
    }

    static float inside(float2 s, constant Turn &u) { return min(min(s.x, u.width - s.x), min(s.y, u.viewHeight - s.y)); }
    static float coverage(float2 s, constant Turn &u) { return smoothstep(-0.6, 0.6, inside(s, u)); }
    static float edgeShade(float2 s, float lift, constant Turn &u) {
        float over = max(0.0, -inside(s, u));
        return over > 0 && over < 14 ? 0.26 * (1 - smoothstep(0.0, 14.0, over)) * lift : 0;
    }

    // The shadow of the lifted leaf beyond its outline, deeper and wider the higher the leaf is in this row.
    static float castShadow(float xi, float eta, float2 pivot, float2 n, float2 t, constant Turn &u) {
        float R = u.radius;
        if (R <= 0.01 || xi <= 0) return 0;
        float2 axis = pivot + t * eta;
        float enter = 0, leave = n.x > 1e-4 ? (u.width - axis.x) / n.x : 1e6;
        if (abs(n.y) > 1e-4) {
            float top = -axis.y / n.y, bottom = (u.viewHeight - axis.y) / n.y;
            enter = max(enter, min(top, bottom)); leave = min(leave, max(top, bottom));
        } else if (axis.y < 0 || axis.y > u.viewHeight) { leave = 0; }
        float rise = clamp(leave, 0.0, R * M_PI_F / 2) / R, height = R * (1 - cos(rise));
        float strength = 0.38 * clamp(R * rise - enter, 0.0, 1.0) * min(1.0, height / 16.0), beyond = xi - R * sin(rise);
        if (strength <= 0 || beyond <= 0) return 0;
        float fall = 1 - smoothstep(0.0, height * 0.9 + 8.0, beyond);
        return strength * fall * fall;
    }

    fragment half4 pageFragment(float4 position [[position]], constant Turn &u [[buffer(0)]], texture2d<half> face [[texture(0)]], texture2d<half> beneath [[texture(1)]]) {
        float2 p = position.xy / u.scale;
        float2 sheet = float2(u.side * (p.x - u.hinge), p.y), pivot = float2(u.flat, u.grab);
        float2 n = float2(cos(u.tilt), sin(u.tilt)), t = float2(-n.y, n.x), from = sheet - pivot;
        float R = u.radius, xi = dot(from, n), eta = dot(from, t), lift = min(1.0, R / 6.0);

        half3 color = u.printed > 0.5 && sheet.x < 0 ? page(face, sheet.x, sheet.y, u.side, u) : page(beneath, sheet.x, sheet.y, u.side, u);
        if (xi <= 0) color = mix(color, front(face, sheet, u), half(coverage(sheet, u)));

        float shadow = castShadow(xi, eta, pivot, n, t, u);
        color *= half(1 - mix(shadow, shadow * 0.35, u.dark));

        if (R > 0.01 && xi > 0 && xi <= R) {
            float angle = asin(clamp(xi / R, 0.0, 1.0));
            float2 near = pivot + n * (R * angle) + t * eta;
            float shade = mix(1 - 0.26 * (1 - cos(angle)), 1 + 0.18 * sin(angle), u.dark);
            color = mix(color, front(face, near, u) * half(shade), half(coverage(near, u)));

            float2 far = pivot + n * (R * (M_PI_F - angle)) + t * eta;
            float edge = edgeShade(far, lift, u), up = clamp(cos(angle), 0.0, 1.0);
            color *= half(1 - mix(edge, edge * 0.3, u.dark));
            float light = mix((0.72 + 0.28 * up) * (1 - 0.07 * smoothstep(0.55, 1.0, up)), 1.14 - 0.14 * up, u.dark);
            color = mix(color, back(face, beneath, far, u) * half(light), half(coverage(far, u)));
        }
        if (xi <= 0) {
            float2 turned = pivot + n * (R * M_PI_F - xi) + t * eta;
            float edge = edgeShade(turned, lift, u);
            color *= half(1 - mix(edge, edge * 0.3, u.dark));
            float crease = R > 0.01 ? 1 - 0.07 * (1 - smoothstep(0.0, R * 0.9, -xi)) : 1;
            color = mix(color, back(face, beneath, turned, u) * half(mix(crease, 1.0, u.dark)), half(coverage(turned, u)));
        }
        return half4(color, 1);
    }
    """
}
