import Foundation
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    let config: AppConfig
    private let audio = AudioAnalyzer()
    private let spotify = SpotifyBridge()
    private var controller: NotchWindowController?

    private var statusItem: NSStatusItem?
    private var statusHeaderItem: NSMenuItem?
    private var audioStatusItem: NSMenuItem?
    private var paletteSwatchItem: NSMenuItem?
    private var demoMenuItem: NSMenuItem?
    private var pinMenuItem: NSMenuItem?
    private var allAudioMenuItem: NSMenuItem?
    private var themeMenuItems: [ColorTheme: NSMenuItem] = [:]
    private var modeMenuItems: [JuliaMode: NSMenuItem] = [:]
    private var zoomMenuItems: [Double: NSMenuItem] = [:]
    private var opacityMenuItems: [Double: NSMenuItem] = [:]
    private var delayMenuItems: [Double: NSMenuItem] = [:]

    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?
    private var lastTerminalLine: String = ""
    private var sessionActive: Bool = false

    init(config: AppConfig) {
        self.config = config
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory) // Notch overlay + subtle menu bar icon, no Dock clutter
        setupSignalHandlers()

        if config.boringCompanion {
            setupBoringNotchWatcher()
            if isBoringNotchRunning() {
                activateSession()
            }
        } else {
            activateSession()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        suspendSession()
        if !config.quiet {
            print("\nNotchCymatics stopped cleanly.")
            fflush(stdout)
        }
    }

    // MARK: - BoringNotch Automatic Companion Lifecycle

    private func setupBoringNotchWatcher() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(
            self,
            selector: #selector(handleAppLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleAppTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
    }

    @objc private func handleAppLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if isBoringNotchApp(app) {
            // Brief 0.6s delay so BoringNotch finishes positioning its notch window first
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self, self.isBoringNotchRunning() else { return }
                self.activateSession()
            }
        }
    }

    @objc private func handleAppTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if isBoringNotchApp(app) && !isBoringNotchRunning() {
            suspendSession()
        }
    }

    private func isBoringNotchApp(_ app: NSRunningApplication) -> Bool {
        if let bid = app.bundleIdentifier?.lowercased(), bid == "theboringteam.boringnotch" {
            return true
        }
        if let name = app.localizedName?.lowercased(),
           name == "theboringnotch" || name == "boringnotch" {
            return true
        }
        return false
    }

    private func isBoringNotchRunning() -> Bool {
        return NSWorkspace.shared.runningApplications.contains { isBoringNotchApp($0) }
    }

    private func activateSession() {
        guard !sessionActive else { return }
        sessionActive = true

        setupMenuBar()
        audio.start()
        spotify.start()

        let ctrl = controller ?? NotchWindowController(config: config, audio: audio, spotify: spotify)
        ctrl.onStatusUpdate = { [weak self] state, features, spState in
            self?.handleStatusUpdate(state: state, features: features, spotify: spState)
        }
        ctrl.onFullScreenToggle = { [weak self] locked in
            self?.pinMenuItem?.state = locked ? .on : .off
        }
        ctrl.onPaletteUpdate = { [weak self] palette in
            self?.updatePaletteMenuSwatches(palette)
        }
        ctrl.onOpacityUpdate = { [weak self] opacity in
            self?.syncOpacityMenuChecks(opacity)
        }
        controller = ctrl
        ctrl.start()

        printStartupBanner()
    }

    private func suspendSession() {
        guard sessionActive else { return }
        sessionActive = false

        controller?.stop()
        spotify.stop()
        audio.stop()

        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        statusHeaderItem = nil
        audioStatusItem = nil
        paletteSwatchItem = nil
        demoMenuItem = nil
        pinMenuItem = nil
        allAudioMenuItem = nil
        themeMenuItems.removeAll()
        modeMenuItems.removeAll()
        zoomMenuItems.removeAll()
        opacityMenuItems.removeAll()
        delayMenuItems.removeAll()
    }

    // MARK: - Signals & Menu Bar

    private func setupSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.suspendSession()
            exit(0)
        }
        intSrc.resume()
        sigIntSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.suspendSession()
            exit(0)
        }
        termSrc.resume()
        sigTermSource = termSrc
    }

    private func setupMenuBar() {
        if statusItem != nil { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            if let img = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "NotchCymatics") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "∿"
            }
            button.toolTip = "NotchCymatics — Spotify + BoringNotch Visualizer"
        }

        let menu = NSMenu()

        let header = NSMenuItem(title: "NotchCymatics: Waiting for Spotify...", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        statusHeaderItem = header

        let audioItem = NSMenuItem(title: "Audio: Initializing...", action: nil, keyEquivalent: "")
        audioItem.isEnabled = false
        menu.addItem(audioItem)
        audioStatusItem = audioItem

        let swatchItem = NSMenuItem(title: "Album Palette", action: nil, keyEquivalent: "")
        swatchItem.isEnabled = false
        menu.addItem(swatchItem)
        paletteSwatchItem = swatchItem
        updatePaletteMenuSwatches(spotify.palette)

        menu.addItem(NSMenuItem.separator())

        let pin = NSMenuItem(title: "Lock Full Screen", action: #selector(togglePinSpread), keyEquivalent: "f")
        pin.target = self
        pin.state = config.pinnedSpread ? .on : .off
        menu.addItem(pin)
        pinMenuItem = pin

        let demo = NSMenuItem(title: "Demo Preview (No Music Needed)", action: #selector(toggleDemo), keyEquivalent: "d")
        demo.target = self
        demo.state = config.demoMode ? .on : .off
        menu.addItem(demo)
        demoMenuItem = demo

        let allAud = NSMenuItem(title: "React to All System Audio", action: #selector(toggleAllAudio), keyEquivalent: "")
        allAud.target = self
        allAud.state = config.allAudio ? .on : .off
        menu.addItem(allAud)
        allAudioMenuItem = allAud

        menu.addItem(NSMenuItem.separator())

        let themeItem = NSMenuItem(title: "Visual Theme", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu()
        for t in ColorTheme.allCases {
            let mi = NSMenuItem(title: t.displayName, action: #selector(selectTheme(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = t.rawValue
            mi.state = (t == config.colorTheme) ? .on : .off
            themeMenu.addItem(mi)
            themeMenuItems[t] = mi
        }
        themeItem.submenu = themeMenu
        menu.addItem(themeItem)

        let modeItem = NSMenuItem(title: "Julia Fractal Mode", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for m in JuliaMode.allCases {
            let mi = NSMenuItem(title: m.displayName, action: #selector(selectJuliaMode(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = m.rawValue
            mi.state = (m == config.juliaMode) ? .on : .off
            modeMenu.addItem(mi)
            modeMenuItems[m] = mi
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        let zoomItem = NSMenuItem(title: "Zoom Loop Speed", action: nil, keyEquivalent: "")
        let zoomMenu = NSMenu()
        for (label, mult) in [("Slow Dreamy (0.6×)", 0.6), ("Normal Loop (1.0×)", 1.0), ("Energetic (1.6×)", 1.6), ("Hyperspeed (2.3×)", 2.3)] {
            let mi = NSMenuItem(title: label, action: #selector(selectZoomSpeed(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = mult
            mi.state = (abs(mult - config.zoomLoopSpeed) < 0.05) ? .on : .off
            zoomMenu.addItem(mi)
            zoomMenuItems[mult] = mi
        }
        zoomItem.submenu = zoomMenu
        menu.addItem(zoomItem)

        let opItem = NSMenuItem(title: "Fractal Opacity (Transparency)", action: nil, keyEquivalent: "")
        let opMenu = NSMenu()
        for (label, val) in [
            ("15% — Subtle Background Work", 0.15),
            ("30% — Ambient Work", 0.30),
            ("50% — Balanced", 0.50),
            ("75% — Vibrant", 0.75),
            ("100% — Full Vivid", 1.00)
        ] {
            let mi = NSMenuItem(title: label, action: #selector(selectOpacityPreset(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = val
            mi.state = (abs(val - config.fractalOpacity) < 0.06) ? .on : .off
            opMenu.addItem(mi)
            opacityMenuItems[val] = mi
        }
        opItem.submenu = opMenu
        menu.addItem(opItem)

        let delayItem = NSMenuItem(title: "Long-Hover Spread Delay", action: nil, keyEquivalent: "")
        let delayMenu = NSMenu()
        for sec in [0.8, 1.2, 1.8, 2.5] {
            let mi = NSMenuItem(title: String(format: "%.1f seconds", sec), action: #selector(selectDelay(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = sec
            mi.state = (abs(sec - config.hoverDelay) < 0.05) ? .on : .off
            delayMenu.addItem(mi)
            delayMenuItems[sec] = mi
        }
        delayItem.submenu = delayMenu
        menu.addItem(delayItem)

        menu.addItem(NSMenuItem.separator())

        let retryTapItem = NSMenuItem(title: "Reconnect Audio Tap", action: #selector(reconnectAudioTap), keyEquivalent: "r")
        retryTapItem.target = self
        menu.addItem(retryTapItem)

        let openPermItem = NSMenuItem(title: "Open System Audio Recording Settings...", action: #selector(openAudioPermissionSettings), keyEquivalent: "")
        openPermItem.target = self
        menu.addItem(openPermItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit NotchCymatics", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
    }

    @objc private func togglePinSpread() {
        let next = !config.pinnedSpread
        controller?.setFullScreenLocked(next)
        pinMenuItem?.state = next ? .on : .off
    }

    @objc private func toggleDemo() {
        config.demoMode.toggle()
        demoMenuItem?.state = config.demoMode ? .on : .off
    }

    @objc private func toggleAllAudio() {
        config.allAudio.toggle()
        allAudioMenuItem?.state = config.allAudio ? .on : .off
    }

    @objc private func selectTheme(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let t = ColorTheme(rawValue: raw) else { return }
        config.colorTheme = t
        for (key, item) in themeMenuItems { item.state = (key == t) ? .on : .off }
    }

    @objc private func selectJuliaMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int, let m = JuliaMode(rawValue: raw) else { return }
        config.juliaMode = m
        for (key, item) in modeMenuItems { item.state = (key == m) ? .on : .off }
    }

    @objc private func selectZoomSpeed(_ sender: NSMenuItem) {
        guard let mult = sender.representedObject as? Double else { return }
        config.zoomLoopSpeed = mult
        for (key, item) in zoomMenuItems { item.state = (abs(key - mult) < 0.05) ? .on : .off }
    }

    @objc private func selectOpacityPreset(_ sender: NSMenuItem) {
        guard let val = sender.representedObject as? Double else { return }
        controller?.setOpacity(val)
        syncOpacityMenuChecks(val)
    }

    private func syncOpacityMenuChecks(_ opacity: Double) {
        for (key, item) in opacityMenuItems {
            item.state = (abs(key - opacity) < 0.06) ? .on : .off
        }
    }

    @objc private func selectDelay(_ sender: NSMenuItem) {
        guard let sec = sender.representedObject as? Double else { return }
        config.hoverDelay = sec
        for (key, item) in delayMenuItems { item.state = (abs(key - sec) < 0.05) ? .on : .off }
    }

    @objc private func reconnectAudioTap() {
        audio.start()
    }

    @objc private func openAudioPermissionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        suspendSession()
        NSApp.terminate(nil)
    }

    private func updatePaletteMenuSwatches(_ palette: AlbumPalette) {
        guard let item = paletteSwatchItem else { return }
        let attributed = NSMutableAttributedString(
            string: "Album Colors:  ",
            attributes: [
                .font: NSFont.menuFont(ofSize: 12),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        for nsCol in palette.nsColors {
            attributed.append(NSAttributedString(
                string: "● ",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 14),
                    .foregroundColor: nsCol
                ]
            ))
        }
        item.attributedTitle = attributed
    }

    private func handleStatusUpdate(state: NotchVisualState, features: AudioFeatures, spotify: SpotifyState) {
        let trackLabel = spotify.trackName.isEmpty
            ? (config.demoMode ? "Demo Mode" : (spotify.isPlaying ? "Spotify Playing" : "Spotify Paused"))
            : "\(spotify.trackName) — \(spotify.artistName)"
        statusHeaderItem?.title = "[\(state.rawValue)] \(trackLabel)"
        audioStatusItem?.title = "Audio: \(features.statusMessage)"

        guard !config.quiet else { return }
        let bpm = Int(features.liveBPM.rounded())
        let volBar = makeMeter(value: features.volumeLevel, width: 8)
        let modeStr = features.hasLiveAudio ? "LIVE-FFT" : (config.demoMode ? "DEMO" : "SYNC")
        let line = String(
            format: "\r\u{1B}[K[%@] %-24s | %3d BPM | Note %-2s | VOL %@ | %@",
            state.rawValue.padding(toLength: 12, withPad: " ", startingAt: 0),
            (String(trackLabel.prefix(24)) as NSString).utf8String!,
            bpm,
            (features.detectedNote as NSString).utf8String!,
            volBar,
            modeStr
        )
        if line != lastTerminalLine {
            lastTerminalLine = line
            fputs(line, stdout)
            fflush(stdout)
        }
    }

    private func makeMeter(value: Double, width: Int) -> String {
        let filled = min(width, max(0, Int((value * Double(width)).rounded())))
        return String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
    }

    private func printStartupBanner() {
        guard !config.quiet else { return }
        let notchStatus = isBoringNotchRunning() ? "Detected" : "Waiting"
        print("""
        ╭──────────────────────────────────────────────────────────────╮
        │  NotchCymatics — 3D Cymatics for Spotify + BoringNotch       │
        ╰──────────────────────────────────────────────────────────────╯
          BoringNotch : \(notchStatus) (layered seamlessly behind notch at level 26)
          Julia Mode  : \(config.juliaMode.displayName)
          Theme       : \(config.colorTheme.displayName)
          Zoom Loop   : \(String(format: "%.1f×", config.zoomLoopSpeed)) continuous zoom-in & pull-back loop
          Hover Delay : \(String(format: "%.1fs", config.hoverDelay)) over the notch to widen
          Audio Tap   : \(audio.statusMessage)
          Controls    : Menu bar waveform icon (∿)  |  Ctrl-C to quit

        Hover over the notch while Spotify plays to bloom transparent Julia fractals.
        Click the notch/fractals to lock them full screen; click the notch again to exit.
        """)
        fflush(stdout)
    }
}
