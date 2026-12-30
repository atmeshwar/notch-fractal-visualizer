import Foundation
import AppKit

/// Sleek non-activating floating transparency pill tucked seamlessly right below BoringNotch.
/// Appears only when hovering BoringNotch (or the pill itself) so you can adjust fractal opacity
/// live without ever stealing focus from the app you're working in!
final class NotchOpacityHUD {
    private let panel: NSPanel
    private let pillView: NSView
    private let slider: NSSlider
    private let minusButton: NSButton
    private let plusButton: NSButton
    private let percentLabel: NSTextField
    private let fullScreenButton: NSButton

    private let hudWidth: CGFloat = 266
    private let hudHeight: CGFloat = 32
    private var currentAlpha: CGFloat = 0.0
    private var isDraggingSlider: Bool = false

    var onOpacityChanged: ((Double) -> Void)?
    var onToggleFullScreen: (() -> Void)?

    var frameInScreen: CGRect { panel.frame }
    var isVisibleOrInteractive: Bool { currentAlpha > 0.05 || isDraggingSlider }

    init(metrics: NotchMetrics, initialOpacity: Double) {
        let initialFrame = Self.computeFrame(metrics: metrics, width: hudWidth, height: hudHeight)

        let p = NSPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: 28) // Sits right beside BoringNotch (27) without covering it
        p.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.isReleasedWhenClosed = false
        p.alphaValue = 0.0
        p.ignoresMouseEvents = true

        let container = NSView(frame: CGRect(x: 0, y: 0, width: hudWidth, height: hudHeight))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(calibratedRed: 0.045, green: 0.048, blue: 0.062, alpha: 0.90).cgColor
        container.layer?.cornerRadius = hudHeight * 0.5
        container.layer?.borderWidth = 1.0
        container.layer?.borderColor = NSColor(white: 1.0, alpha: 0.16).cgColor

        // Opacity icon
        let iconView = NSImageView(frame: CGRect(x: 11, y: 9, width: 14, height: 14))
        if let sym = NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: "Opacity") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            iconView.image = sym.withSymbolConfiguration(cfg)
            iconView.contentTintColor = NSColor(white: 0.85, alpha: 0.9)
        }
        container.addSubview(iconView)

        // Minus button
        let minusBtn = NSButton(frame: CGRect(x: 28, y: 6, width: 20, height: 20))
        minusBtn.title = "−"
        minusBtn.isBordered = false
        minusBtn.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        minusBtn.contentTintColor = NSColor(white: 0.90, alpha: 0.95)
        minusBtn.toolTip = "More Transparent (-10%)"
        container.addSubview(minusBtn)

        // Continuous opacity slider
        let sl = NSSlider(value: initialOpacity, minValue: 0.08, maxValue: 1.0, target: nil, action: nil)
        sl.frame = CGRect(x: 50, y: 7, width: 116, height: 18)
        sl.isContinuous = true
        sl.controlSize = .small
        sl.appearance = NSAppearance(named: .darkAqua)
        sl.toolTip = "Fractal Visibility / Transparency"
        container.addSubview(sl)

        // Plus button
        let plusBtn = NSButton(frame: CGRect(x: 168, y: 6, width: 20, height: 20))
        plusBtn.title = "+"
        plusBtn.isBordered = false
        plusBtn.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        plusBtn.contentTintColor = NSColor(white: 0.90, alpha: 0.95)
        plusBtn.toolTip = "More Visible (+10%)"
        container.addSubview(plusBtn)

        // Percentage readout
        let pct = NSTextField(labelWithString: "\(Int((initialOpacity * 100).rounded()))%")
        pct.frame = CGRect(x: 189, y: 8, width: 38, height: 16)
        pct.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        pct.textColor = NSColor(white: 0.92, alpha: 0.95)
        pct.alignment = .right
        container.addSubview(pct)

        // Subtle divider
        let div = NSView(frame: CGRect(x: 232, y: 8, width: 1, height: 16))
        div.wantsLayer = true
        div.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.16).cgColor
        container.addSubview(div)

        // Full screen toggle button
        let fsBtn = NSButton(frame: CGRect(x: 237, y: 6, width: 22, height: 20))
        fsBtn.isBordered = false
        if let sym = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Toggle Full Screen") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            fsBtn.image = sym.withSymbolConfiguration(cfg)
            fsBtn.contentTintColor = NSColor(white: 0.88, alpha: 0.95)
        } else {
            fsBtn.title = "⤢"
        }
        fsBtn.toolTip = "Lock / Exit Full Screen"
        container.addSubview(fsBtn)

        p.contentView = container
        p.orderFrontRegardless()

        self.panel = p
        self.pillView = container
        self.slider = sl
        self.minusButton = minusBtn
        self.plusButton = plusBtn
        self.percentLabel = pct
        self.fullScreenButton = fsBtn

        // Bind actions
        sl.target = self
        sl.action = #selector(sliderChanged(_:))
        minusBtn.target = self
        minusBtn.action = #selector(decreaseOpacity)
        plusBtn.target = self
        plusBtn.action = #selector(increaseOpacity)
        fsBtn.target = self
        fsBtn.action = #selector(toggleFullScreenClicked)
    }

    private static func computeFrame(metrics: NotchMetrics, width: CGFloat, height: CGFloat) -> CGRect {
        let sf = metrics.screenFrame
        // Position tucked cleanly 4pt underneath BoringNotch's open 210pt panel!
        let originX = metrics.notchCenterX - width * 0.5
        let originY = sf.maxY - 214.0 - height
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    func reposition(metrics: NotchMetrics) {
        panel.setFrame(Self.computeFrame(metrics: metrics, width: hudWidth, height: hudHeight), display: false)
    }

    func setOpacityValue(_ opacity: Double) {
        let clamped = min(1.0, max(0.08, opacity))
        slider.doubleValue = clamped
        percentLabel.stringValue = "\(Int((clamped * 100).rounded()))%"
    }

    func updateAccentColor(_ color: NSColor) {
        pillView.layer?.borderColor = color.withAlphaComponent(0.32).cgColor
    }

    func updateFullScreenState(_ locked: Bool) {
        let symbolName = locked ? "xmark.circle.fill" : "arrow.up.left.and.arrow.down.right"
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: locked ? "Exit Full Screen" : "Full Screen") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            fullScreenButton.image = sym.withSymbolConfiguration(cfg)
            fullScreenButton.contentTintColor = locked
                ? NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.45, alpha: 0.98)
                : NSColor(white: 0.88, alpha: 0.95)
        }
        fullScreenButton.toolTip = locked ? "Exit Full Screen" : "Lock Full Screen"
    }

    func updateVisibility(targetVisible: Bool, dt: Double) {
        if isDraggingSlider && (NSEvent.pressedMouseButtons & 1) == 0 {
            isDraggingSlider = false
        }
        let target: CGFloat = (targetVisible || isDraggingSlider) ? 1.0 : 0.0
        let speed = target > currentAlpha ? 10.0 : 7.5
        currentAlpha += (target - currentAlpha) * CGFloat(1.0 - exp(-dt * speed))
        if currentAlpha < 0.005 && target == 0 { currentAlpha = 0 }
        if currentAlpha > 0.995 && target == 1 { currentAlpha = 1 }

        panel.alphaValue = currentAlpha
        let interactive = currentAlpha > 0.15
        if panel.ignoresMouseEvents == interactive {
            panel.ignoresMouseEvents = !interactive
        }
        if currentAlpha > 0.01 && !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func contains(screenPoint: CGPoint, padding: CGFloat = 10) -> Bool {
        return panel.frame.insetBy(dx: -padding, dy: -padding).contains(screenPoint)
    }

    func hideImmediately() {
        currentAlpha = 0
        isDraggingSlider = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        let event = NSApp.currentEvent
        if event?.type == .leftMouseUp {
            isDraggingSlider = false
        } else if event?.type == .leftMouseDragged || event?.type == .leftMouseDown {
            isDraggingSlider = true
        }
        let val = min(1.0, max(0.08, sender.doubleValue))
        percentLabel.stringValue = "\(Int((val * 100).rounded()))%"
        onOpacityChanged?(val)
    }

    @objc private func decreaseOpacity() {
        let next = max(0.08, (slider.doubleValue * 10.0).rounded() / 10.0 - 0.10)
        setOpacityValue(next)
        onOpacityChanged?(next)
    }

    @objc private func increaseOpacity() {
        let next = min(1.0, (slider.doubleValue * 10.0).rounded() / 10.0 + 0.10)
        setOpacityValue(next)
        onOpacityChanged?(next)
    }

    @objc private func toggleFullScreenClicked() {
        onToggleFullScreen?()
    }
}
