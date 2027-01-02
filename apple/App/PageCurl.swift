// A page bending over like paper. The shape of the leaf, its spring and its shading come from Sheafs
// (https://github.com/kad-air/sheafs), reduced to what pictures of a web view need.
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
import Foundation
import Metal
import simd

/// One leaf of paper, bound at x = 0 and `width` wide: flat up to a line, then around a cylinder of `radius` that lies
/// on that line, then flat again on top of itself. Paper does not stretch, so a point `d` past the line has travelled
/// `d` along that path.
struct PageCurl: Equatable {
    let width: Double
    let height: Double
    /// The height at which the free edge is held, and where the line crosses it.
    let grab: Double
    let flat: Double
    let radius: Double
    /// How far the line leans, so that a corner leads.
    let tilt: Double

    /// The leaf with the point at `grab` on its free edge carried to `point`. The bound edge never lifts, so close to
    /// the spine the point gives up its height first and then the bend flattens.
    init(width: Double, height: Double, grab: Double, to point: SIMD2<Double>) {
        self.width = width; self.height = height; self.grab = grab
        let bend = width * Self.roundness, across = min(2 * width, max(0, width - point.x)), up = grab - point.y
        guard across > 0, width > 0 else { flat = width; radius = bend; tilt = 0; return }
        func crossing(_ tilt: Double) -> Double { width - Self.past(across / cos(tilt), radius: bend) / cos(tilt) }
        guard crossing(0) >= 0 else { flat = 0; radius = (2 * width - across) / .pi; tilt = 0; return }
        // The first bit of a pull lifts the edge evenly. A lean would fold half the page over at once.
        let wanted = max(-1, min(1, atan2(up, across))) * min(1, across / (width * 0.15)), far = wanted > 0 ? height - grab : grab
        func bound(_ tilt: Double) -> Bool { crossing(tilt) >= tan(abs(tilt)) * max(0, far) }
        var held = wanted
        if !bound(wanted) {
            var low = 0.0, high = 1.0
            for _ in 0..<24 { let middle = (low + high) / 2; if bound(wanted * middle) { low = middle } else { high = middle } }
            held = wanted * low
        }
        tilt = held; flat = crossing(held); radius = bend
    }

    private static let roundness = 0.155
    /// How far the free edge has to be pulled for an upright leaf to bend at `place`.
    static func pull(bendingAt place: Double, width: Double) -> Double {
        let bend = width * roundness, past = width + bend - min(width, max(0, place))
        if past >= width { return 2 * width - .pi * max(0, place) }
        // Too little paper to reach around the bend ends in its free edge, which is then what the finger is on.
        if past < .pi / 2 * bend { return width - min(width, place) }
        return past >= .pi * bend ? 2 * past - .pi * bend : past - bend * sin(past / bend)
    }

    /// How far past the line a point lies once the bend has pulled it back by `pull`.
    private static func past(_ pull: Double, radius: Double) -> Double {
        if pull >= .pi * radius { return (pull + .pi * radius) / 2 }
        var low = 0.0, high = Double.pi * radius
        for _ in 0..<40 { let middle = (low + high) / 2; if middle - radius * sin(middle / radius) < pull { low = middle } else { high = middle } }
        return (low + high) / 2
    }

    /// Where a point of the flat leaf is now.
    func place(_ point: SIMD2<Double>) -> SIMD2<Double> {
        let normal = SIMD2(cos(tilt), sin(tilt)), past = simd_dot(point - SIMD2(flat, grab), normal)
        guard past > 0 else { return point }
        let now = past <= .pi * radius && radius > 0 ? radius * sin(past / radius) : .pi * radius - past
        return point + normal * (now - past)
    }
}

/// Critically damped, since paper settling onto paper does not bounce, and exact at any frame rate.
struct PageSpring {
    var value: Double
    var velocity: Double
    let target: Double
    var stiffness = 14.0
    /// How far past the target it aims, so that it arrives there with some speed left instead of creeping up to it.
    var beyond = 0.0
    mutating func step(_ time: Double) {
        let aim = target + (target > 0 ? beyond : -beyond), offset = value - aim, pull = velocity + stiffness * offset, decay = exp(-stiffness * time)
        value = aim + (offset + pull * time) * decay
        velocity = (velocity - stiffness * pull * time) * decay
    }
    var settled: Bool { abs(value - target) < 0.002 && abs(velocity) < 0.05 || target == 1 && value >= 1 || target == 0 && value <= 0 && velocity <= 0 }
}

/// Draws the page on show and the leaves turning over it.
struct PageCurlRenderer {
    /// What every leaf in the air shares, since they all go the same way.
    struct Sheet {
        var size: SIMD2<Double>
        /// Where the leaves are bound, which way they lie from there, and how wide they are.
        var hinge: Double
        var leftward: Bool
        var width: Double
        /// One of two facing pages has the page it lands on printed on its back.
        var printed: Bool
        /// Leaves of a lone page that come back land on top of the ones before them.
        var returning: Bool
        var paper: SIMD3<Float>
        var dark: Bool
    }
    struct Leaf {
        /// Pictures of the whole screen: one with the face of the leaf on it, one with what it uncovers. Each is blank
        /// paper until it is known, and then comes into view.
        var face: MTLTexture?
        var beneath: MTLTexture?
        var faceKnown: Float = 1
        var beneathKnown: Float = 1
        var curl: PageCurl
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let ground: MTLRenderPipelineState
    private let paper: MTLRenderPipelineState
    private let blank: MTLTexture

    /// Nil where Metal is missing, and pages slide instead.
    init?(format: MTLPixelFormat) {
        // Compiled on the device, so building the app needs no Metal toolchain.
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        let library: MTLLibrary
        do { library = try device.makeLibrary(source: Self.shader, options: nil) } catch { assertionFailure("The page shader does not compile: \(error)"); return nil }
        func pipeline(_ fragment: String, blends: Bool) -> MTLRenderPipelineState? {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "pageVertex"); descriptor.fragmentFunction = library.makeFunction(name: fragment)
            guard let target = descriptor.colorAttachments[0] else { return nil }
            target.pixelFormat = format; target.isBlendingEnabled = blends
            target.sourceRGBBlendFactor = .one; target.sourceAlphaBlendFactor = .one
            target.destinationRGBBlendFactor = .oneMinusSourceAlpha; target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        guard let ground = pipeline("groundFragment", blends: false), let paper = pipeline("leafFragment", blends: true),
              let blank = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)) else { return nil }
        self.device = device; self.queue = queue; self.ground = ground; self.paper = paper; self.blank = blank
    }

    /// Floats in the order of `Turn` in the shader.
    private struct Uniforms {
        var viewWidth: Float, viewHeight: Float, scale: Float, width: Float, hinge: Float, side: Float
        var flat: Float, radius: Float, tilt: Float, grab: Float, printed: Float, dark: Float, red: Float, green: Float, blue: Float
        var faceKnown: Float, beneathKnown: Float
    }

    /// `leaves` in the order their turns began.
    func draw(_ leaves: [Leaf], on sheet: Sheet, scale: Double, into pass: MTLRenderPassDescriptor) -> MTLCommandBuffer? {
        guard let first = leaves.first, let last = leaves.last, let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        func uniforms(_ leaf: Leaf) -> Uniforms {
            .init(viewWidth: Float(sheet.size.x), viewHeight: Float(sheet.size.y), scale: Float(scale), width: Float(sheet.width), hinge: Float(sheet.hinge), side: sheet.leftward ? -1 : 1,
                  flat: Float(leaf.curl.flat), radius: Float(leaf.curl.radius), tilt: Float(leaf.curl.tilt), grab: Float(leaf.curl.grab), printed: sheet.printed ? 1 : 0, dark: sheet.dark ? 1 : 0,
                  red: sheet.paper.x, green: sheet.paper.y, blue: sheet.paper.z, faceKnown: leaf.face == nil ? 0 : leaf.faceKnown, beneathKnown: leaf.beneath == nil ? 0 : leaf.beneathKnown)
        }
        func fill(_ values: Uniforms, face: MTLTexture?, beneath: MTLTexture?) {
            var values = values
            encoder.setFragmentBytes(&values, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(face ?? blank, index: 0); encoder.setFragmentTexture(beneath ?? blank, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        // The last leaf uncovers the newest page; the page the first one lands on stays until it gets there.
        let uncovers = sheet.returning ? first : last
        var base = uniforms(first)
        base.beneathKnown = uncovers.beneath == nil ? 0 : uncovers.beneathKnown
        encoder.setRenderPipelineState(ground)
        fill(base, face: first.face, beneath: uncovers.beneath)

        encoder.setRenderPipelineState(paper)
        let newestFirst = leaves.reversed().map { $0 }
        guard sheet.printed else {
            for leaf in sheet.returning ? leaves : newestFirst { fill(uniforms(leaf), face: leaf.face, beneath: leaf.beneath) }
            encoder.endEncoding()
            return buffer
        }
        // Of two stacks of pages, the older leaf lies higher where it came from and lower where it lands.
        let wide = Int((sheet.size.x * scale).rounded()), high = Int((sheet.size.y * scale).rounded()), middle = min(wide, max(0, Int((sheet.hinge * scale).rounded())))
        let left = MTLScissorRect(x: 0, y: 0, width: middle, height: high), right = MTLScissorRect(x: middle, y: 0, width: wide - middle, height: high)
        for (part, order) in [(sheet.leftward ? left : right, newestFirst), (sheet.leftward ? right : left, leaves)] where part.width > 0 {
            encoder.setScissorRect(part)
            for leaf in order { fill(uniforms(leaf), face: leaf.face, beneath: leaf.beneath) }
        }
        encoder.endEncoding()
        return buffer
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Turn { float viewWidth, viewHeight, scale, width, hinge, side, flat, radius, tilt, grab, printed, dark, red, green, blue, faceKnown, beneathKnown; };

    vertex float4 pageVertex(uint id [[vertex_id]]) { return float4(id == 2 ? 3.0 : -1.0, id == 1 ? 3.0 : -1.0, 0, 1); }

    constexpr sampler pages(address::clamp_to_edge, filter::linear);

    static half3 blank(constant Turn &u) { return half3(u.red, u.green, u.blue); }
    // `across` runs from the spine to the free edge, whichever side the leaf is on.
    static half3 page(texture2d<half> picture, float known, float across, float y, float side, constant Turn &u) {
        return mix(blank(u), picture.sample(pages, float2((u.hinge + side * across) / u.viewWidth, y / u.viewHeight), level(0)).rgb, half(known));
    }
    static half3 front(texture2d<half> face, float2 s, constant Turn &u) { return page(face, u.faceKnown, s.x, s.y, u.side, u); }
    // A lone page is printed on one side, so its back is paper with the front showing through.
    static half3 back(texture2d<half> face, texture2d<half> beneath, float2 s, constant Turn &u) {
        if (u.printed > 0.5) return page(beneath, u.beneathKnown, s.x, s.y, -u.side, u);
        return mix(blank(u), front(face, s, u), half(0.13));
    }

    fragment half4 groundFragment(float4 position [[position]], constant Turn &u [[buffer(0)]], texture2d<half> face [[texture(0)]], texture2d<half> beneath [[texture(1)]]) {
        float2 p = position.xy / u.scale;
        float across = u.side * (p.x - u.hinge);
        return half4(across < 0 ? page(face, u.faceKnown, across, p.y, u.side, u) : page(beneath, u.beneathKnown, across, p.y, u.side, u), 1);
    }

    static float inside(float2 s, constant Turn &u) { return min(min(s.x, u.width - s.x), min(s.y, u.viewHeight - s.y)); }
    static float coverage(float2 s, constant Turn &u) { return smoothstep(-0.6, 0.6, inside(s, u)); }
    // What the turned part of the leaf keeps the light from, just outside its outline.
    static float edgeShade(float2 s, float lift, constant Turn &u) {
        float over = max(0.0, -inside(s, u)), reach = 10 + 16 * lift;
        float fall = 1 - smoothstep(0.0, reach, over);
        return over > 0 ? 0.3 * fall * fall * lift : 0;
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
        float strength = 0.42 * clamp(R * rise - enter, 0.0, 1.0) * min(1.0, height / 16.0), beyond = xi - R * sin(rise);
        // The outline is softened by a pixel, which shows what lies under it.
        if (strength <= 0 || beyond <= -1.5) return 0;
        float fall = 1 - smoothstep(0.0, height * 1.1 + 8.0, max(0.0, beyond));
        return strength * fall * fall;
    }

    // Both keep the colour premultiplied, so a leaf can be laid over whatever is already drawn.
    static half4 lay(half4 under, half3 color, float cover) { half c = half(cover); return half4(under.rgb * (1 - c) + color * c, under.a * (1 - c) + c); }
    static half4 darken(half4 under, float amount) { half s = half(1 - amount); return half4(under.rgb * s, 1 - (1 - under.a) * s); }

    // Shade cannot be seen on a dark page, so there a raised leaf catches light instead.
    static half3 lit(half3 color, float shade, float glow, constant Turn &u) { return u.dark > 0.5 ? min(color + half(glow), half3(1)) : color * half(shade); }

    fragment half4 leafFragment(float4 position [[position]], constant Turn &u [[buffer(0)]], texture2d<half> face [[texture(0)]], texture2d<half> beneath [[texture(1)]]) {
        float2 p = position.xy / u.scale;
        float2 sheet = float2(u.side * (p.x - u.hinge), p.y), pivot = float2(u.flat, u.grab);
        float2 n = float2(cos(u.tilt), sin(u.tilt)), t = float2(-n.y, n.x), from = sheet - pivot;
        float R = u.radius, xi = dot(from, n), eta = dot(from, t), lift = min(1.0, R / 24.0);

        half4 color = half4(0);
        if (xi <= 0) color = lay(color, front(face, sheet, u), coverage(sheet, u));

        color = darken(color, castShadow(xi, eta, pivot, n, t, u));

        if (R > 0.01 && xi > 0 && xi <= R) {
            float angle = asin(clamp(xi / R, 0.0, 1.0)), outline = clamp((R - xi) * u.scale, 0.0, 1.0);
            float2 near = pivot + n * (R * angle) + t * eta;
            color = lay(color, lit(front(face, near, u), 1 - 0.34 * (1 - cos(angle)), 0.07 * (1 - cos(angle)) * lift, u), coverage(near, u) * outline);

            float2 far = pivot + n * (R * (M_PI_F - angle)) + t * eta;
            float edge = edgeShade(far, lift, u), up = clamp(cos(angle), 0.0, 1.0);
            color = darken(color, edge * outline);
            // The back is darkest where it stands upright, catches the light as it leans over and dims as it levels out.
            float gloss = smoothstep(0.0, 0.72, up) * (1 - smoothstep(0.72, 1.0, up));
            half3 paper = lit(back(face, beneath, far, u), 0.58 + 0.34 * smoothstep(0.0, 0.8, up) + 0.1 * gloss, (0.075 + 0.12 * gloss) * lift, u);
            color = lay(color, paper, coverage(far, u) * outline);
        }
        if (xi <= 0) {
            float2 turned = pivot + n * (R * M_PI_F - xi) + t * eta;
            float edge = edgeShade(turned, lift, u);
            color = darken(color, edge);
            // The back levels out into full light as it nears the page it lands on.
            float level = smoothstep(0.0, max(R, 1.0) * 1.6, -xi);
            half3 paper = lit(back(face, beneath, turned, u), mix(1.0, mix(0.92, 0.985, level), lift), 0.075 * lift, u);
            color = lay(color, paper, coverage(turned, u));
        }
        return color;
    }
    """
}
