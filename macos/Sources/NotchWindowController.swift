import Foundation
import AppKit
import CoreGraphics
import simd

enum NotchVisualState: String {
    case hidden = "HIDDEN"
    case hoverOpen = "NOTCH HOVER"
    case hoverSpread = "HOVER SPREAD"
    case fullScreen = "FULL SCREEN"
}

final class NotchWindowController {
    private let config: AppConfig
    private let audio: AudioAnalyzer
    private let spotify: SpotifyBridge
    private let juliaEngine = JuliaStateEngine()

    private var window: NSWindow!
    private var juliaView: MetalJuliaView!
    private var opacityHUD: NotchOpacityHUD!
    private var metrics: NotchMetrics

    private var timer: Timer?
    private var globalMouseMonitor: Any?
    private var globalKeyMonitor: Any?
    private var lastFrameTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var elapsedTime: Double = 0.0
    private var lastTelemetryTime: CFAbsoluteTime = 0.0

    // Hover + Click-to-FullScreen state
    private var hoverStartTime: CFAbsoluteTime? = nil
    private var hoverLeaveTime: CFAbsoluteTime? = nil
    private var isHoveringNotch: Bool = false
    private var isHoverSpread: Bool = false
    private var isFullScreenLocked: Bool = false
    private var fullScreenLockedAt: CFAbsoluteTime = 0.0
    private var lastClickHandledAt: CFAbsoluteTime = 0.0
    private var prevLeftMouseDown: Bool = false

    private var openProgress: Double = 0.0
    private var spreadProgress: Double = 0.0
    private var fullScreenProgress: Double = 0.0
    private var hoverCharge: Double = 0.0
    private var currentState: NotchVisualState = .hidden
    private var lastMusicSpread: CGFloat = 0.4
    private var lastTrackedTrackID: String = ""

    // Smooth 4-color album cover palette cross-fade
    private var displayPalette: AlbumPalette = .defaultPalette
    private var targetPalette: AlbumPalette = .defaultPalette

    var onStatusUpdate: ((NotchVisualState, AudioFeatures, SpotifyState) -> Void)?
    var onFullScreenToggle: ((Bool) -> Void)?
    var onPaletteUpdate: ((AlbumPalette) -> Void)?
    var onOpacityUpdate: ((Double) -> Void)?

    init(config: AppConfig, audio: AudioAnalyzer, spotify: SpotifyBridge) {
        self.config = config
        self.audio = audio
        self.spotify = spotify
        self.metrics = NotchMetrics.detect(preferredScreenUUID: spotify.state.boringNotchScreenUUID)
        self.isFullScreenLocked = config.pinnedSpread

        setupWindow()
        setupOpacityHUD()
        bindCallbacks()
    }

    func setFullScreenLocked(_ locked: Bool) {
        isFullScreenLocked = locked
        config.pinnedSpread = locked
        if locked {
            fullScreenLockedAt = CFAbsoluteTimeGetCurrent()
        }
        opacityHUD?.updateFullScreenState(locked)
        onFullScreenToggle?(locked)
    }

    func setOpacity(_ opacity: Double) {
        config.saveOpacity(opacity)
        opacityHUD?.setOpacityValue(config.fractalOpacity)
        onOpacityUpdate?(config.fractalOpacity)
    }

    private func setupWindow() {
        // Full-screen 100% transparent click-through Metal overlay anchored at layer 26
        // (right BEHIND BoringNotch at layer 27, above menu bar & apps)
        let sf = metrics.screenFrame

        let win = NSWindow(
            contentRect: sf,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = NSWindow.Level(rawValue: 26)
        win.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        win.isReleasedWhenClosed = false

        let view = MetalJuliaView(frame: CGRect(origin: .zero, size: sf.size))
        view.notchWidth = metrics.notchWidth
        view.notchHeight = metrics.notchHeight
        view.notchLocalCenterX = metrics.notchCenterX - sf.minX

        win.contentView = view
        win.orderFrontRegardless()

        self.window = win
        self.juliaView = view
    }

    private func setupOpacityHUD() {
        let hud = NotchOpacityHUD(metrics: metrics, initialOpacity: config.fractalOpacity)
        hud.updateFullScreenState(isFullScreenLocked)
        hud.onOpacityChanged = { [weak self] newOpacity in
            guard let self = self else { return }
            self.config.saveOpacity(newOpacity)
            self.onOpacityUpdate?(newOpacity)
        }
        hud.onToggleFullScreen = { [weak self] in
            guard let self = self else { return }
            self.setFullScreenLocked(!self.isFullScreenLocked)
        }
        self.opacityHUD = hud
    }

    private func bindCallbacks() {
        spotify.onPaletteChange = { [weak self] palette in
            self?.targetPalette = palette
            if let primary = palette.nsColors.first {
                self?.opacityHUD?.updateAccentColor(primary)
            }
            self?.onPaletteUpdate?(palette)
        }
    }

    @objc private func handleScreenChange() {
        metrics = NotchMetrics.detect(preferredScreenUUID: spotify.state.boringNotchScreenUUID)
        let sf = metrics.screenFrame
        window.setFrame(sf, display: false)
        juliaView.frame = CGRect(origin: .zero, size: sf.size)
        juliaView.notchWidth = metrics.notchWidth
        juliaView.notchHeight = metrics.notchHeight
        juliaView.notchLocalCenterX = metrics.notchCenterX - sf.minX
        juliaView.updateDrawableSize()
        opacityHUD?.reposition(metrics: metrics)
    }

    func start() {
        stop()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        handleScreenChange()
        window.orderFrontRegardless()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            DispatchQueue.main.async {
                self?.handleLeftClickAtCurrentMouse()
            }
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { // Escape
                DispatchQueue.main.async {
                    if self?.isFullScreenLocked == true {
                        self?.setFullScreenLocked(false)
                    }
                }
            }
        }

        lastFrameTime = CFAbsoluteTimeGetCurrent()
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let m = globalMouseMonitor {
            NSEvent.removeMonitor(m)
            globalMouseMonitor = nil
        }
        if let k = globalKeyMonitor {
            NSEvent.removeMonitor(k)
            globalKeyMonitor = nil
        }
        NotificationCenter.default.removeObserver(self)
        openProgress = 0
        spreadProgress = 0
        fullScreenProgress = 0
        hoverCharge = 0
        hoverStartTime = nil
        hoverLeaveTime = nil
        isHoveringNotch = false
        isHoverSpread = false
        isFullScreenLocked = false
        juliaEngine.reset()
        juliaView.openProgress = 0
        juliaView.spreadProgress = 0
        juliaView.fullScreenProgress = 0
        juliaView.clearToTransparentIfNeeded()
        opacityHUD?.hideImmediately()
        window.orderOut(nil)
    }

    private func handleLeftClickAtCurrentMouse() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastClickHandledAt > 0.28 else { return }

        let mouse = NSEvent.mouseLocation
        // Never treat drags/clicks on the transparency slider pill as full-screen toggles!
        if opacityHUD.isVisibleOrInteractive && opacityHUD.contains(screenPoint: mouse, padding: 6) {
            return
        }

        let sf = metrics.screenFrame
        let distFromTop = sf.maxY - mouse.y
        let dxFromNotch = abs(mouse.x - metrics.notchCenterX)

        let inNotchClickZone = (distFromTop >= -4 && distFromTop <= 228) && (dxFromNotch <= 340)

        let localMouse = CGPoint(x: mouse.x - sf.minX, y: mouse.y - sf.minY)
        let visibleBox = juliaView.activeBoxDimensions(musicSpread: lastMusicSpread).rect
        let inVisibleFractal = (openProgress > 0.08) && visibleBox.contains(localMouse)

        if isFullScreenLocked {
            // Clicking the notch area again exits full screen cleanly
            if (now - fullScreenLockedAt > 0.35) && (distFromTop >= -4 && distFromTop <= 96) && (dxFromNotch <= 260) {
                lastClickHandledAt = now
                setFullScreenLocked(false)
            }
            return
        }

        if openProgress > 0.08 && (inNotchClickZone || inVisibleFractal) {
            lastClickHandledAt = now
            setFullScreenLocked(true)
        }
    }

    private func tick() {
        let now = CFAbsoluteTimeGetCurrent()
        let dt = min(0.05, max(1.0 / 240.0, now - lastFrameTime))
        lastFrameTime = now
        elapsedTime += dt

        if config.pinnedSpread != isFullScreenLocked {
            isFullScreenLocked = config.pinnedSpread
            if isFullScreenLocked { fullScreenLockedAt = now }
        }

        // Zero-permission click edge detector
        let leftDown = (NSEvent.pressedMouseButtons & 1) != 0
        if leftDown && !prevLeftMouseDown {
            handleLeftClickAtCurrentMouse()
        }
        prevLeftMouseDown = leftDown

        let sState = spotify.state
        if !sState.trackID.isEmpty && sState.trackID != lastTrackedTrackID {
            lastTrackedTrackID = sState.trackID
            audio.resetTrackTrackers()
        }
        let trackSeed = sState.trackID.isEmpty ? 42 : sState.trackID.hashValue
        let shouldSynthesizeFallback = config.demoMode || sState.isPlaying
        let features = audio.sampleFeatures(
            dt: dt,
            fallbackActive: shouldSynthesizeFallback,
            fallbackSeed: trackSeed,
            time: elapsedTime
        )

        let musicActive = config.demoMode
            || sState.isPlaying
            || (config.allAudio && features.hasLiveAudio && features.rms > 0.025)

        if !musicActive && isFullScreenLocked && !config.demoMode {
            setFullScreenLocked(false)
        }

        let mouse = NSEvent.mouseLocation
        let sf = metrics.screenFrame
        let distFromTop = sf.maxY - mouse.y
        let dxFromNotch = abs(mouse.x - metrics.notchCenterX)

        let inCompactNotchZone = (distFromTop >= -4 && distFromTop <= max(54, metrics.notchHeight + 22))
            && (dxFromNotch <= max(185, metrics.notchWidth * 0.5 + 100))
        let inHUDZone = opacityHUD.isVisibleOrInteractive && opacityHUD.contains(screenPoint: mouse, padding: 14)
        let inExpandedNotchZone = ((distFromTop >= -4 && distFromTop <= 258) && (dxFromNotch <= 345)) || inHUDZone

        let inHoverZone = (isHoveringNotch || isHoverSpread || opacityHUD.isVisibleOrInteractive)
            ? inExpandedNotchZone
            : inCompactNotchZone

        // Hover-only reveal (unless clicked to lock full screen)
        if musicActive {
            if inHoverZone {
                hoverLeaveTime = nil
                isHoveringNotch = true
                if hoverStartTime == nil {
                    hoverStartTime = now
                }
                let dwell = now - (hoverStartTime ?? now)
                let chargeStart = min(0.35, config.hoverDelay * 0.3)
                let chargeSpan = max(0.15, config.hoverDelay - chargeStart)
                hoverCharge = min(1.0, max(0.0, (dwell - chargeStart) / chargeSpan))
                if dwell >= config.hoverDelay {
                    isHoverSpread = true
                }
            } else {
                hoverStartTime = nil
                hoverCharge = max(0.0, hoverCharge - dt * 3.8)
                if isHoveringNotch || isHoverSpread {
                    if hoverLeaveTime == nil {
                        hoverLeaveTime = now
                    }
                    if let leftAt = hoverLeaveTime, (now - leftAt) >= 0.28 {
                        isHoveringNotch = false
                        isHoverSpread = false
                        hoverLeaveTime = nil
                    }
                }
            }
        } else {
            hoverStartTime = nil
            hoverLeaveTime = nil
            isHoveringNotch = false
            isHoverSpread = false
            hoverCharge = max(0.0, hoverCharge - dt * 4.5)
        }

        let shouldShow = (musicActive && (isHoveringNotch || isHoverSpread)) || isFullScreenLocked
        // Show the sleek BoringNotch-attached transparency slider whenever hovering the notch while visuals are active
        let showOpacityHUD = shouldShow && (isHoveringNotch || inHUDZone || (isFullScreenLocked && inExpandedNotchZone))
        opacityHUD.updateVisibility(targetVisible: showOpacityHUD, dt: dt)

        let targetOpen: Double = shouldShow ? 1.0 : 0.0
        let targetSpread: Double = (musicActive && isHoverSpread && !isFullScreenLocked) ? 1.0 : 0.0
        let targetFull: Double = isFullScreenLocked ? 1.0 : 0.0

        let openSpeed = targetOpen > openProgress ? 7.2 : 5.6
        openProgress += (targetOpen - openProgress) * (1.0 - exp(-dt * openSpeed))
        if openProgress < 0.002 && targetOpen == 0 { openProgress = 0 }

        let spreadSpeed = targetSpread > spreadProgress ? 4.4 : 5.4
        spreadProgress += (targetSpread - spreadProgress) * (1.0 - exp(-dt * spreadSpeed))
        if spreadProgress < 0.002 && targetSpread == 0 { spreadProgress = 0 }

        let fullSpeed = targetFull > fullScreenProgress ? 4.2 : 5.8
        fullScreenProgress += (targetFull - fullScreenProgress) * (1.0 - exp(-dt * fullSpeed))
        if fullScreenProgress < 0.002 && targetFull == 0 { fullScreenProgress = 0 }

        let hintVal: Float
        if isFullScreenLocked {
            let age = now - fullScreenLockedAt
            if age < 2.8 {
                let fadeIn = min(1.0, age / 0.35)
                let fadeOut = age > 2.0 ? max(0.0, 1.0 - (age - 2.0) / 0.8) : 1.0
                hintVal = Float(fadeIn * fadeOut)
            } else if inCompactNotchZone {
                hintVal = 0.85
            } else {
                hintVal = 0.0
            }
        } else {
            hintVal = 0.0
        }

        if openProgress < 0.02 {
            currentState = .hidden
        } else if fullScreenProgress > 0.25 {
            currentState = .fullScreen
        } else if spreadProgress > 0.25 {
            currentState = .hoverSpread
        } else {
            currentState = .hoverOpen
        }

        let blendFrac = Float(1.0 - exp(-dt * 2.8))
        displayPalette = displayPalette.blended(toward: targetPalette, fraction: blendFrac)

        let mouseNormX = max(-1.0, min(1.0, (mouse.x - metrics.notchCenterX) / (sf.width * 0.45)))
        let mouseNormY = max(-1.0, min(1.0, ((sf.maxY - sf.height * 0.35) - mouse.y) / (sf.height * 0.4)))

        if openProgress > 0.005 {
            let jState = juliaEngine.step(
                dt: dt,
                features: features,
                mode: config.juliaMode,
                zoomLoopSpeed: config.zoomLoopSpeed,
                mouseNorm: CGPoint(x: mouseNormX, y: mouseNormY)
            )
            lastMusicSpread = CGFloat(jState.volumeSize)

            juliaView.openProgress = CGFloat(openProgress)
            juliaView.spreadProgress = CGFloat(spreadProgress)
            juliaView.fullScreenProgress = CGFloat(fullScreenProgress)
            juliaView.hoverCharge = CGFloat(hoverCharge)

            let box = juliaView.activeBoxDimensions(musicSpread: lastMusicSpread)
            let scale = Float(window.backingScaleFactor)

            // Original fire R/G/B intensities (when theme == .original)
            let rInt = Float(0.68 + features.bass * 2.35)
            let gInt = Float(0.36 + features.mid * 1.15)
            let bInt = Float(0.18 + features.treble * 0.95)
            let themeIdx: Float
            switch config.colorTheme {
            case .album:    themeIdx = 0.0
            case .original: themeIdx = 1.0
            case .neon:     themeIdx = 2.0
            }

            let c0 = displayPalette.colors[0]
            let c1 = displayPalette.colors[1]
            let c2 = displayPalette.colors[2]
            let c3 = displayPalette.colors[3]

            let uniforms = JuliaUniforms(
                resolution: SIMD2<Float>(Float(sf.width) * scale, Float(sf.height) * scale),
                notchOrigin: SIMD2<Float>(Float(box.notchOriginTopDown.x) * scale, Float(box.notchOriginTopDown.y) * scale),
                juliaC: jState.c,
                zoomAnchor: jState.anchor,
                colorRGB: SIMD4<Float>(rInt, gInt, bInt, themeIdx),
                palette0: SIMD4<Float>(c0.x, c0.y, c0.z, jState.bpmBeatAngle),
                palette1: SIMD4<Float>(c1.x, c1.y, c1.z, jState.colorCycle),
                palette2: SIMD4<Float>(c2.x, c2.y, c2.z, Float(config.fractalOpacity)),
                palette3: SIMD4<Float>(c3.x, c3.y, c3.z, jState.volumeSize),
                zoomParams: SIMD4<Float>(jState.zoomFactor, jState.volumeSize, Float(openProgress), Float(fullScreenProgress)),
                boxParams: SIMD4<Float>(Float(box.rect.width) * scale, Float(box.rect.height) * scale, Float(metrics.notchWidth) * scale, Float(features.beatPulse)),
                audioParams: SIMD4<Float>(Float(features.bass), Float(features.mid), Float(features.treble), Float(features.rms))
            )

            if !window.isVisible {
                window.orderFrontRegardless()
            }
            juliaView.renderFrame(uniforms: uniforms)

            let hintText = sState.trackName.isEmpty
                ? "Full Screen Julia Fractal · Click notch to exit"
                : "\(sState.trackName) · Click notch to exit full screen"
            juliaView.updateHint(text: hintText, alpha: hintVal * Float(openProgress))
        } else {
            juliaView.openProgress = 0
            juliaView.spreadProgress = 0
            juliaView.fullScreenProgress = 0
            juliaView.clearToTransparentIfNeeded()
        }

        if now - lastTelemetryTime >= 0.5 {
            lastTelemetryTime = now
            onStatusUpdate?(currentState, features, sState)
        }
    }
}
