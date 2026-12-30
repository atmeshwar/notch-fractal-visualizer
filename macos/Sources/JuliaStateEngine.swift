import Foundation
import simd

/// Uniform buffer passed directly to the Apple Silicon Metal Julia Set fragment shader every frame.
/// Memory layout must match `struct JuliaUniforms` in MSL exactly (16-byte aligned SIMD types).
struct JuliaUniforms {
    var resolution: SIMD2<Float>        // drawable pixel width, height
    var notchOrigin: SIMD2<Float>       // notch center in top-down pixel coordinates
    var juliaC: SIMD2<Float>            // SHAPE driven by TUNE (live pitch + 12-tone chromagram)
    var zoomAnchor: SIMD2<Float>        // repelling fixed point on J(c) so zoom always enters lush fractal detail
    var colorRGB: SIMD4<Float>          // original R, G, B intensities + theme index (0=album, 1=original, 2=neon)
    var palette0: SIMD4<Float>          // Album primary color 1 (r, g, b, bpmBeatAngle)
    var palette1: SIMD4<Float>          // Album primary color 2 (r, g, b, colorCyclePhase)
    var palette2: SIMD4<Float>          // Album primary color 3 (r, g, b, userOpacity)
    var palette3: SIMD4<Float>          // Album primary color 4 (r, g, b, volumeSize)
    var zoomParams: SIMD4<Float>        // x = zoomFactor (BPM-synced loop), y = volumeSpread (0..1), z = openProgress, w = fullScreenProgress
    var boxParams: SIMD4<Float>         // x = boxWidthPx, y = boxHeightPx, z = notchWidthPx, w = beatPulse
    var audioParams: SIMD4<Float>       // x = bass, y = mid, z = treble, w = rms
}

/// Decoupled musical Julia Set controller:
///   - TUNE (12-tone chromagram + melody pitch height) -> SHAPE (`juliaC`)
///   - VOLUME (track-relative dynamic loudness)        -> SIZE (`volumeSize` & outward spread)
///   - LIVE BPM (real-time autocorrelation tempo)      -> SPEED (zoom loop, rotation, & color flow)
final class JuliaStateEngine {
    private var bpmPhaseBeats: Double = 0.0    // total beats elapsed at liveBPM
    private var zoomLoopPhase: Double = 0.0    // 0..1 (1 full zoom-in + pull-back loop = 8 musical bars = 32 beats)
    private var colorCyclePhase: Double = 0.0  // 0..1 (1 full 4-color cycle = 4 musical bars = 16 beats)
    private var orbitAccum: Double = Double.pi * 0.5

    private var smoothVolumeSize: Double = 0.45
    private var smoothBPM: Double = 116.0
    private var smoothAnchor = SIMD2<Double>(0.0, 0.0)
    private var smoothC = SIMD2<Double>(-0.7885, 0.0)

    func reset() {
        zoomLoopPhase = 0.0
    }

    func step(
        dt: Double,
        features: AudioFeatures,
        mode: JuliaMode,
        zoomLoopSpeed: Double,
        mouseNorm: CGPoint
    ) -> (
        c: SIMD2<Float>,
        anchor: SIMD2<Float>,
        zoomFactor: Float,
        volumeSize: Float,
        colorCycle: Float,
        bpmBeatAngle: Float
    ) {
        let clampedDT = min(0.05, max(1.0 / 240.0, dt))

        // =========================================================================
        // 1. LIVE BPM -> SPEED (zoom loop, orbital rotation, and color ripple speed)
        // =========================================================================
        let targetBPM = max(65.0, min(180.0, features.liveBPM))
        smoothBPM += (targetBPM - smoothBPM) * (1.0 - exp(-clampedDT * 3.5))
        let beatsPerSec = smoothBPM / 60.0
        let dBeats = clampedDT * beatsPerSec
        bpmPhaseBeats += dBeats

        // 1 full zoom-in & pull-back loop = 8 musical bars (32 beats) at the song's LIVE BPM!
        zoomLoopPhase = (zoomLoopPhase + (dBeats / 32.0) * zoomLoopSpeed).truncatingRemainder(dividingBy: 1.0)

        // 1 full 4-color album cycle = 4 musical bars (16 beats) at the song's LIVE BPM!
        colorCyclePhase = (colorCyclePhase + (dBeats / 16.0)).truncatingRemainder(dividingBy: 1.0)

        // Smooth asymmetric zoom loop:
        //   72% of the 8-bar phrase: steady hypnotic ZOOM IN (growing larger & larger)
        //   28% of the 8-bar phrase: silky glide BACK out to seamlessly start the next pattern!
        let zoomCurve: Double
        if zoomLoopPhase < 0.72 {
            let u = zoomLoopPhase / 0.72
            zoomCurve = u * u * (3.0 - 2.0 * u)
        } else {
            let u = (zoomLoopPhase - 0.72) / 0.28
            zoomCurve = 1.0 - (u * u * (3.0 - 2.0 * u))
        }

        // Gentle on-beat breathing pulse strictly locked to the live BPM beat clock
        let beatSin = sin(features.beatPhase * 2.0 * .pi)
        let onBeatBreath = 1.0 + max(0.0, beatSin) * 0.08 + features.beatPulse * 0.14
        let zoomFactor = Float(pow(5.6, zoomCurve) * onBeatBreath)

        // =========================================================================
        // 2. VOLUME -> SIZE (quiet verse = delicate compact fractal, loud drop = huge!)
        // =========================================================================
        let targetVol = max(0.08, min(1.0, features.volumeLevel * 0.82 + features.bass * 0.18))
        let volRate = targetVol > smoothVolumeSize ? 11.0 : 4.2 // Snappy swell on drops, smooth exhale on breakdowns
        smoothVolumeSize += (targetVol - smoothVolumeSize) * (1.0 - exp(-clampedDT * volRate))

        // =========================================================================
        // 3. TUNE (Live Melody Pitch + 12-Tone Chromagram) -> SHAPE (`juliaC`)
        // =========================================================================
        // Harmonic tension gently shifts |c| across the magic Julia boundary (0.768 .. 0.802)
        // so single pure vocal/piano notes vs rich dense chords sculpt distinct fractal textures!
        let juliaRadius = 0.770 + features.harmonicTension * 0.032

        // Combine 12-tone musical pitch class (`chromaAngle`) + melody register (`melodyPitchNorm`)
        // so melodic movement & chord progressions visibly reshape the fractal's geometry!
        let pitchSwing = (features.melodyPitchNorm - 0.5) * 1.45 // -0.72 .. +0.72 rad from melody height
        let chromaSwing = features.chromaAngle * 0.38             // -1.2 .. +1.2 rad from chord/note pitch class
        let barGentleSway = sin(bpmPhaseBeats * (Double.pi / 8.0)) * 0.18 // gentle 16-beat musical phrase drift

        var targetC: SIMD2<Double>
        switch mode {
        case .harmonicSwing:
            // Default: pure Tune-to-Shape mapping centered in the richest Julia spiral region around PI!
            let y = Double.pi + sin(pitchSwing + chromaSwing + barGentleSway) * (Double.pi * 0.52)
            targetC = SIMD2<Double>(juliaRadius * cos(y), juliaRadius * sin(y))

        case .continuousOrbit:
            // Mode 0: BPM-paced continuous orbit warped by the live melody & chromagram!
            orbitAccum += dBeats * 0.14
            let y = orbitAccum + pitchSwing * 0.9 + chromaSwing * 0.6
            targetC = SIMD2<Double>(juliaRadius * cos(y), juliaRadius * sin(y))

        case .volumePulse:
            // Mode 1: Pitch-height driven fan around PI/2
            let y = Double.pi * 0.5 + features.melodyPitchNorm * Double.pi + chromaSwing * 0.35
            targetC = SIMD2<Double>(juliaRadius * cos(y), juliaRadius * sin(y))

        case .mouseWarp:
            // Mode 3: Live Tune-to-Shape + interactive mouse warping
            let y = Double.pi + sin(pitchSwing + chromaSwing + barGentleSway) * (Double.pi * 0.52)
            let mx = Double(mouseNorm.x) * 0.22
            let my = Double(mouseNorm.y) * 0.22
            targetC = SIMD2<Double>(juliaRadius * cos(y) + mx, juliaRadius * sin(y) + my)
        }

        // Smooth musical glide between notes/chords so shape morphs organically without jitter
        let shapeAlpha = 1.0 - exp(-clampedDT * 4.8)
        smoothC += (targetC - smoothC) * shapeAlpha

        // Compute repelling fixed point z* = 0.5 * (1 + sqrt(1 - 4c)) strictly on the Julia boundary J(c)
        // so the BPM-synced zoom loop ALWAYS zooms into lush swirling fractal spirals!
        let discRe = 1.0 - 4.0 * smoothC.x
        let discIm = -4.0 * smoothC.y
        let discMag = hypot(discRe, discIm)
        let sqrtRe = sqrt(max(0.0, (discMag + discRe) * 0.5))
        let sqrtIm = (discIm >= 0 ? 1.0 : -1.0) * sqrt(max(0.0, (discMag - discRe) * 0.5))
        let fixedPt = SIMD2<Double>(0.5 * (1.0 + sqrtRe), 0.5 * sqrtIm)
        let clampedAnchor = SIMD2<Double>(
            max(-0.85, min(0.85, fixedPt.x * 0.78)),
            max(-0.85, min(0.85, fixedPt.y * 0.78))
        )
        smoothAnchor += (clampedAnchor - smoothAnchor) * (1.0 - exp(-clampedDT * 3.5))

        // Beat-synced angle in radians (1 full gentle sway every 8 beats = 2 bars at liveBPM!)
        let bpmBeatAngle = Float((bpmPhaseBeats * (Double.pi / 4.0)).truncatingRemainder(dividingBy: 2.0 * Double.pi))

        return (
            c: SIMD2<Float>(Float(smoothC.x), Float(smoothC.y)),
            anchor: SIMD2<Float>(Float(smoothAnchor.x), Float(smoothAnchor.y)),
            zoomFactor: zoomFactor,
            volumeSize: Float(smoothVolumeSize),
            colorCycle: Float(colorCyclePhase),
            bpmBeatAngle: bpmBeatAngle
        )
    }
}
