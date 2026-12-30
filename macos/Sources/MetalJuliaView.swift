import Foundation
import AppKit
import CoreGraphics
import Metal
import QuartzCore

struct NotchMetrics {
    let screenFrame: CGRect
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    let notchCenterX: CGFloat

    static func detect(preferredScreenUUID: String?) -> NotchMetrics {
        let screens = NSScreen.screens
        var target: NSScreen?

        if let uuidStr = preferredScreenUUID {
            for s in screens {
                if let screenNum = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                   let cfUUID = CGDisplayCreateUUIDFromDisplayID(screenNum)?.takeRetainedValue() {
                    let sUUID = CFUUIDCreateString(nil, cfUUID) as String
                    if sUUID.caseInsensitiveCompare(uuidStr) == .orderedSame {
                        target = s
                        break
                    }
                }
            }
        }

        if target == nil {
            target = screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? screens.first
        }

        guard let screen = target else {
            return NotchMetrics(
                screenFrame: CGRect(x: 0, y: 0, width: 1470, height: 956),
                notchWidth: 180,
                notchHeight: 32,
                notchCenterX: 735
            )
        }

        let frame = screen.frame
        let safeTop = screen.safeAreaInsets.top
        var notchW: CGFloat = 180
        var notchCenterX: CGFloat = frame.midX

        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            let gap = right.minX - left.maxX
            if gap > 60 && gap < 420 {
                notchW = gap
                notchCenterX = (left.maxX + right.minX) * 0.5
            }
        }

        let notchH: CGFloat = safeTop > 0 ? safeTop : 32
        return NotchMetrics(
            screenFrame: frame,
            notchWidth: notchW,
            notchHeight: notchH,
            notchCenterX: notchCenterX
        )
    }
}

/// Hardware-accelerated Apple Silicon Metal view rendering the transparent, notch-emanating
/// Julia Set fractal from `fractal-music-visualizer-main` with music-reactive spread & zoom loop.
final class MetalJuliaView: NSView {
    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var metalLayer: CAMetalLayer?

    private var hintPillLayer: CALayer?
    private var hintTextLayer: CATextLayer?

    var openProgress: CGFloat = 0.0
    var spreadProgress: CGFloat = 0.0
    var fullScreenProgress: CGFloat = 0.0
    var hoverCharge: CGFloat = 0.0
    var notchWidth: CGFloat = 180
    var notchHeight: CGFloat = 32
    var notchLocalCenterX: CGFloat = 735

    private var lastClearedTransparent: Bool = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupMetal()
        setupHintOverlay()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        setupMetal()
        setupHintOverlay()
    }

    override func makeBackingLayer() -> CALayer {
        let ml = CAMetalLayer()
        ml.pixelFormat = .bgra8Unorm
        ml.isOpaque = false
        ml.backgroundColor = NSColor.clear.cgColor
        ml.framebufferOnly = true
        ml.allowsNextDrawableTimeout = false
        self.metalLayer = ml
        return ml
    }

    override var isOpaque: Bool { false }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    func updateDrawableSize() {
        guard let ml = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        ml.contentsScale = scale
        ml.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
    }

    /// Computes the live rectangular box dimensions (in AppKit points) for hover click detection & shader bounds.
    func activeBoxDimensions(musicSpread: CGFloat = 0.4) -> (rect: CGRect, notchOriginTopDown: CGPoint) {
        let w = bounds.width
        let h = bounds.height
        let cx = notchLocalCenterX

        let pOpen = easeOutCubic(openProgress)
        let pSpread = easeInOutCubic(spreadProgress)
        let pFull = easeInOutCubic(fullScreenProgress)

        // VOLUME -> SIZE: live volume directly expands/contracts the box reach out from the notch!
        let volNorm = max(0.08, min(1.0, musicSpread))
        let musicExpandW = (volNorm - 0.35) * 320.0 * (1.0 - pFull)
        let musicExpandH = (volNorm - 0.35) * 210.0 * (1.0 - pFull)

        let compactW: CGFloat = min(w * 0.94, max(540, max(760, w * 0.54) + musicExpandW))
        let compactH: CGFloat = min(h * 0.82, max(280, max(380, h * 0.40) + musicExpandH))

        let hoverSpreadW: CGFloat = min(w, w * 0.88 + musicExpandW * 0.4)
        let hoverSpreadH: CGFloat = min(h, h * 0.78 + musicExpandH * 0.4)

        let hoverW = lerp(compactW, hoverSpreadW, pSpread)
        let hoverH = lerp(compactH, hoverSpreadH, pSpread)

        // Click -> smoothly extend to 100% FULL SCREEN
        let targetW = lerp(hoverW, w, pFull)
        let targetH = lerp(hoverH, h, pFull)

        let curW = lerp(notchWidth * 0.65, targetW, pOpen)
        let curH = lerp(notchHeight, targetH, pOpen)

        let chargeW = max(0, 920.0 - compactW) * hoverCharge * (1.0 - pSpread) * (1.0 - pFull)
        let chargeH = max(0, 480.0 - compactH) * hoverCharge * (1.0 - pSpread) * (1.0 - pFull)

        let finalW = min(w, curW + chargeW)
        let finalH = min(h, curH + chargeH)

        let leftX = max(0, min(w - finalW, cx - finalW * 0.5))
        let bottomY = max(0, h - finalH)
        let rect = CGRect(x: leftX, y: bottomY, width: finalW, height: finalH)

        // Top-down Metal pixel space: y = 0 is top edge of screen (right inside the MacBook notch!)
        let notchOriginTopDown = CGPoint(x: cx, y: notchHeight * 0.35)
        return (rect, notchOriginTopDown)
    }

    private func setupMetal() {
        guard let dev = MTLCreateSystemDefaultDevice() else { return }
        device = dev
        commandQueue = dev.makeCommandQueue()

        if let ml = layer as? CAMetalLayer {
            ml.device = dev
            metalLayer = ml
        }

        do {
            let library = try dev.makeLibrary(source: Self.metalShaderSource, options: nil)
            guard let vFunc = library.makeFunction(name: "julia_vertex"),
                  let fFunc = library.makeFunction(name: "julia_fragment") else { return }

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vFunc
            desc.fragmentFunction = fFunc
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = false
            pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            fputs("Metal shader compilation error: \(error)\n", stderr)
        }
    }

    private func setupHintOverlay() {
        let pill = CALayer()
        pill.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: 0.52).cgColor
        pill.cornerRadius = 14
        pill.opacity = 0
        pill.zPosition = 10

        let text = CATextLayer()
        text.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        text.fontSize = 12
        text.foregroundColor = NSColor(white: 0.96, alpha: 0.94).cgColor
        text.alignmentMode = .center
        text.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0

        pill.addSublayer(text)
        layer?.addSublayer(pill)
        hintPillLayer = pill
        hintTextLayer = text
    }

    func updateHint(text: String, alpha: Float) {
        guard let pill = hintPillLayer, let textLayer = hintTextLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if alpha <= 0.01 {
            pill.opacity = 0
        } else {
            textLayer.string = text
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]
            let sz = (text as NSString).size(withAttributes: attrs)
            let pw = sz.width + 28
            let ph = sz.height + 12
            pill.frame = CGRect(x: notchLocalCenterX - pw * 0.5, y: 30, width: pw, height: ph)
            textLayer.frame = CGRect(x: 0, y: (ph - sz.height) * 0.5 - 1, width: pw, height: sz.height + 2)
            pill.opacity = alpha
        }
        CATransaction.commit()
    }

    /// Clears the Metal layer cleanly to 100% transparent once when hidden so idle GPU usage is 0%.
    func clearToTransparentIfNeeded() {
        updateHint(text: "", alpha: 0)
        guard !lastClearedTransparent else { return }
        lastClearedTransparent = true

        guard let ml = metalLayer,
              let queue = commandQueue,
              let drawable = ml.nextDrawable(),
              let cmdBuf = queue.makeCommandBuffer() else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) {
            enc.endEncoding()
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    func renderFrame(uniforms: JuliaUniforms) {
        guard let ml = metalLayer,
              let queue = commandQueue,
              let pipeline = pipelineState else { return }

        updateDrawableSize()
        guard let drawable = ml.nextDrawable(),
              let cmdBuf = queue.makeCommandBuffer() else { return }

        lastClearedTransparent = false

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipeline)

        var u = uniforms
        u.resolution = SIMD2<Float>(Float(drawable.texture.width), Float(drawable.texture.height))
        enc.setFragmentBytes(&u, length: MemoryLayout<JuliaUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    @inline(__always) private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    @inline(__always) private func easeOutCubic(_ t: CGFloat) -> CGFloat {
        let u = 1.0 - max(0.0, min(1.0, t))
        return 1.0 - u * u * u
    }

    @inline(__always) private func easeInOutCubic(_ t: CGFloat) -> CGFloat {
        let x = max(0.0, min(1.0, t))
        return x < 0.5 ? 4.0 * x * x * x : 1.0 - pow(-2.0 * x + 2.0, 3.0) / 2.0
    }

    // MARK: - Apple Silicon Metal Shader (Faithful Julia Set from fractal-music-visualizer-main)

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
    };

    struct JuliaUniforms {
        float2 resolution;
        float2 notchOrigin;
        float2 juliaC;
        float2 zoomAnchor;
        float4 colorRGB;    // original r, g, b intensities + theme (0=album, 1=original, 2=neon)
        float4 palette0;    // Album primary color 1 (r, g, b, bpmBeatAngle)
        float4 palette1;    // Album primary color 2 (r, g, b, colorCyclePhase)
        float4 palette2;    // Album primary color 3 (r, g, b, userOpacity)
        float4 palette3;    // Album primary color 4 (r, g, b, volumeSize)
        float4 zoomParams;  // x=zoomFactor, y=volumeSpread, z=openProgress, w=fullScreenProgress
        float4 boxParams;   // x=boxWidthPx, y=boxHeightPx, z=notchWidthPx, w=beatPulse
        float4 audioParams; // x=bass, y=mid, z=treble, w=rms
    };

    vertex VertexOut julia_vertex(uint vid [[vertex_id]]) {
        const float2 pos[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        return out;
    }

    inline float2 mul_c(float2 a, float2 b) {
        return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
    }

    inline float3 hsv2rgb(float3 c) {
        float4 K = float4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
        float3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
        return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
    }

    // Smooth cyclic 4-stop interpolation across the 4 primary colors of the Spotify album cover
    inline float3 sample_album_palette(float t, float3 p0, float3 p1, float3 p2, float3 p3) {
        float u = fract(t) * 4.0;
        if (u < 1.0) {
            return mix(p0, p1, smoothstep(0.0, 1.0, u));
        } else if (u < 2.0) {
            return mix(p1, p2, smoothstep(0.0, 1.0, u - 1.0));
        } else if (u < 3.0) {
            return mix(p2, p3, smoothstep(0.0, 1.0, u - 2.0));
        } else {
            return mix(p3, p0, smoothstep(0.0, 1.0, u - 3.0));
        }
    }

    // Smooth continuous Julia escape-time matching fractal-music-visualizer-main's exact
    // pow(i / 2.0, 0.5) * 0.15 luminescence curve, with smooth fractional escape so
    // deep continuous zoom loops stay silky-smooth with zero banding!
    inline float2 eval_julia(float2 z, float2 c) {
        float minOrbitTrap = 1e6;
        for (int i = 0; i < 160; i++) {
            z = mul_c(z, z) + c;
            float r2 = dot(z, z);
            minOrbitTrap = min(minOrbitTrap, r2);
            if (r2 > 10000.0) { // length(z) > 100.0
                float logZn = 0.5 * log(r2);
                float nu = log(max(1e-5, logZn / log(2.0))) / log(2.0);
                float smoothI = max(0.0, float(i) + 1.0 - nu);
                float val = pow(smoothI * 0.5, 0.5) * 0.15;
                return float2(val, smoothI);
            }
        }
        return float2(1.0, 160.0);
    }

    fragment float4 julia_fragment(VertexOut in [[stage_in]], constant JuliaUniforms& u [[buffer(0)]]) {
        float openP = u.zoomParams.z;
        if (openP <= 0.002) {
            return float4(0.0);
        }

        float2 px = in.position.xy; // Top-down pixel coords (y=0 at top bezel / MacBook notch!)
        float2 rel = px - u.notchOrigin;

        float boxW = max(1.0, u.boxParams.x);
        float boxH = max(1.0, u.boxParams.y);
        float notchW = max(40.0, u.boxParams.z);
        float fullP = u.zoomParams.w;
        float musicSpread = u.zoomParams.y;
        float beatPulse = u.boxParams.w;

        // Early reject pixels completely outside the active notch/hover box (huge GPU savings!)
        if (fullP < 0.99) {
            if (abs(rel.x) > boxW * 0.54 || px.y > boxH + 16.0) {
                return float4(0.0);
            }
        }

        // 1. Notch-Anchored Tapered Spread Envelope ("thinnest points spreading out from the notch")
        // Near the notch (y ~ 0), the active funnel starts razor-thin right at the notch mouth
        // and flares smoothly wider as it extends downward & outward in response to the music!
        float yNorm = clamp(max(0.0, rel.y) / max(1.0, boxH), 0.0, 1.25);

        // Music-reactive outward flare curve:
        // Thin pinched stem emerging out of the notch -> blooming wide across the box / full screen!
        float startHalfW = mix(notchW * 0.22, notchW * 0.36, musicSpread);
        float flareExp = mix(0.68, 0.52, musicSpread * 0.6 + fullP * 0.4);
        float musicFlare = 1.0 + musicSpread * 0.32 + beatPulse * 0.14;
        float maxHalfW = boxW * 0.52;
        float allowedHalfW = mix(startHalfW, maxHalfW, pow(clamp(yNorm, 0.0, 1.0), flareExp) * musicFlare);
        allowedHalfW = min(maxHalfW, allowedHalfW);

        // In full screen, allow full width smoothly below the top notch throat while still tapering cleanly into the notch!
        float xNorm = abs(rel.x) / max(1.0, allowedHalfW);
        float edgeMaskX = 1.0 - smoothstep(0.62, 1.02, xNorm);
        float edgeMaskY = 1.0 - smoothstep(0.76, 1.02, yNorm);
        // Smooth emergence right out of the notch lip
        float topMask = smoothstep(-notchW * 0.12, notchW * 0.08, rel.y);
        float containerMask = mix(edgeMaskX * edgeMaskY, mix(edgeMaskX, 1.0, smoothstep(0.04, 0.28, yNorm)) * (1.0 - smoothstep(0.92, 1.04, yNorm)), fullP) * topMask;

        if (containerMask <= 0.002) {
            return float4(0.0);
        }

        // 2. Complex Plane Coordinate Mapping:
        // Pinch the complex coordinate space right at the notch mouth so the Julia set's
        // thinnest, most delicate filaments literally squeeze out of the notch and bloom wide!
        float refScale = mix(min(boxW, boxH), min(u.resolution.x, u.resolution.y), fullP);
        float2 st = rel / max(1.0, refScale);

        // Subtle conformal funnel pinch near the notch (yNorm -> 0): stretches x slightly near the notch
        // so the fractal starts as fine thin tendrils at the notch and opens into sweeping spirals below!
        float pinch = mix(1.85 - musicSpread * 0.35, 1.0, smoothstep(0.0, 0.36, yNorm));
        float2 fanned = float2(st.x * pinch, st.y - mix(0.46, 0.50, fullP));

        // Subtle BPM-synchronized rotation sway (moves strictly in tempo with liveBPM!)
        float bpmAngle = u.palette0.w;
        float volumeSize = clamp(u.palette3.w, 0.08, 1.0);
        float rot = sin(bpmAngle) * 0.24;
        float cr = cos(rot), sr = sin(rot);
        fanned = float2(fanned.x * cr - fanned.y * sr, fanned.x * sr + fanned.y * cr);

        // 3. VOLUME -> SIZE & LIVE BPM -> ZOOM LOOP SPEED
        // Quiet parts -> larger viewScale (smaller, compact fractal); loud choruses -> smaller viewScale (huge fractal!)
        float zoomFactor = max(0.5, u.zoomParams.x);
        float volumeScale = mix(1.42, 0.72, volumeSize); // Higher volume physically grows the fractal larger!
        float baseSpan = mix(2.70, 2.30, fullP) * volumeScale;
        float viewScale = baseSpan / zoomFactor;

        // As zoomFactor increases (1x -> 6x), smoothly lock onto the repelling fixed point `zoomAnchor`
        // strictly on the Julia set boundary so the pattern grows larger and larger with endless rich detail!
        float anchorBlend = clamp((zoomFactor - 1.0) / 2.2, 0.0, 0.92);
        float2 z = fanned * viewScale + u.zoomAnchor * anchorBlend;

        // Evaluate the Julia Set!
        float2 jRes = eval_julia(z, u.juliaC);
        float x = jRes.x;
        float smoothI = jRes.y;

        // 4. Coloring (0 = 4-Primary-Color Album Cover Palette, 1 = Original Fire R/G/B, 2 = Neon Prism)
        float theme = u.colorRGB.w;
        float3 rgb;
        if (theme < 0.5) {
            // Dynamic 4-primary-color album cover palette flowing through the fractal & reacting to bass/mid/treble!
            float colorCycle = u.palette1.w;
            float radialWave = yNorm * 0.26;
            float fractalBand = smoothI * 0.020;
            float audioShift = u.audioParams.x * 0.22 + u.audioParams.y * 0.14 + u.audioParams.z * 0.10;
            float colorT = fract(fractalBand + radialWave + colorCycle + audioShift);

            float3 mainCol = sample_album_palette(colorT, u.palette0.rgb, u.palette1.rgb, u.palette2.rgb, u.palette3.rgb);
            // Blend a complementary shimmer from the album's secondary accents on high treble & deep tendrils
            float3 accentCol = sample_album_palette(colorT + 0.5, u.palette0.rgb, u.palette1.rgb, u.palette2.rgb, u.palette3.rgb);
            float shimmerMix = clamp(u.audioParams.z * 0.42 + smoothstep(0.55, 1.05, x) * 0.35, 0.0, 0.65);
            float3 blended = mix(mainCol, accentCol, shimmerMix);

            float energyLift = 0.88 + u.audioParams.w * 0.58 + u.audioParams.x * 0.28;
            rgb = blended * (pow(clamp(x, 0.0, 1.4), 0.78) * energyLift);

            // Luminous highlight right in the hottest spiral cores & beat hits
            float hotCore = smoothstep(0.68, 1.15, x);
            float3 highlightTint = mix(u.palette2.rgb, float3(1.0), 0.62);
            rgb += highlightTint * hotCore * (0.28 + beatPulse * 0.26);
        } else if (theme < 1.5) {
            // Original gradient(x) = (x*r, x*g, x*b) from fractal-music-visualizer-main/+page.svelte
            float3 base = float3(x * u.colorRGB.x, x * u.colorRGB.y, x * u.colorRGB.z);
            float hotCore = smoothstep(0.62, 1.15, x);
            rgb = base + float3(1.0, 0.88, 0.72) * hotCore * (0.28 + beatPulse * 0.22);
        } else {
            // Iridescent prism spectrum (tempo-locked to live BPM!)
            float hue = fract(0.58 + smoothI * 0.018 + u.palette1.w + u.audioParams.x * 0.18);
            float sat = mix(0.88, 0.35, smoothstep(0.72, 1.15, x));
            float val = clamp(x * (1.35 + u.audioParams.w * 0.45), 0.0, 1.35);
            rgb = hsv2rgb(float3(hue, sat, val));
        }

        // 5. Transparent Background Masking + Live User Opacity Control!
        // Background pixels that escape immediately (i = 0..4, x < 0.20) become 100% transparent!
        // Delicate fractal tendrils & glowing spirals emerge cleanly with zero black box!
        float filamentAlpha = smoothstep(0.18, 0.56, x);
        // Enhance fine bright fractal filament edges so even the thinnest points near the notch glow crisply
        float edgeGlow = smoothstep(0.14, 0.38, x) * 0.35;
        float userOpacity = clamp(u.palette2.w, 0.05, 1.0);
        float alpha = clamp((filamentAlpha + edgeGlow) * containerMask * openP, 0.0, 0.96) * userOpacity;

        // Soft luminous boost right on beat hits
        rgb *= (1.0 + beatPulse * 0.22);
        rgb = clamp(rgb, 0.0, 1.0);

        // Premultiplied alpha output for crystal-clear transparent CAMetalLayer compositing!
        return float4(rgb * alpha, alpha);
    }
    """
}
