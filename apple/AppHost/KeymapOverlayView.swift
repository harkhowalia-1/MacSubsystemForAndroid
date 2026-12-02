// Mac Android Subsystem - Visual HUD overlay and drag-to-place Controls Editor
// for `TouchKeymapper`.
//
// In normal play, the overlay passes all clicks through and only shows a brief
// status pill when FPS Aim Mode toggles. In Edit Mode, it lets the player drag
// the WASD joystick, Aim anchor, and action buttons directly onto any game's
// on-screen HUD buttons, adjust mouse sensitivity, or reset to defaults.
//
// Licensed under the GNU General Public License v3 or later.

import AppKit
import AVFoundation

@MainActor
final class KeymapOverlayView: NSView {
    enum DragTarget: Equatable {
        case dpad
        case aim
        case button(Int)
    }

    var keymapper: TouchKeymapper? {
        didSet {
            syncControls()
            needsDisplay = true
        }
    }

    /// Size of the Android frame in pixels (must stay in sync with `AndroidDisplayView.frameSize`).
    var frameSize = CGSize(width: 1, height: 1) {
        didSet { needsDisplay = true }
    }

    var isEditing = false {
        didSet {
            guard isEditing != oldValue else { return }
            toolbar.isHidden = !isEditing
            if isEditing {
                syncControls()
                hideToastImmediately()
            }
            needsDisplay = true
        }
    }

    var onFinishEditing: (() -> Void)?

    private var activeDrag: DragTarget?
    private let toolbar = NSVisualEffectView()
    private let sensitivitySlider = NSSlider()
    private let sensitivityValueLabel = NSTextField(labelWithString: "1.8×")
    private let toastBox = NSVisualEffectView()
    private let toastLabel = NSTextField(labelWithString: "")
    private var toastWork: DispatchWorkItem?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setupToolbar()
        setupToast()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: - Toast

    func showToast(_ message: String, duration: TimeInterval = 2.4) {
        guard !isEditing else { return }
        toastWork?.cancel()
        toastLabel.stringValue = message
        toastBox.isHidden = false
        toastBox.alphaValue = 1

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                self.toastBox.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.toastBox.isHidden = true
                }
            })
        }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func hideToastImmediately() {
        toastWork?.cancel()
        toastWork = nil
        toastBox.isHidden = true
        toastBox.alphaValue = 0
    }

    // MARK: - Subviews

    private func setupToolbar() {
        toolbar.material = .hudWindow
        toolbar.state = .active
        toolbar.blendingMode = .withinWindow
        toolbar.wantsLayer = true
        toolbar.layer?.cornerRadius = 10
        toolbar.layer?.borderWidth = 1
        toolbar.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.isHidden = true

        let hint = NSTextField(labelWithString: "Drag controls onto the game's buttons")
        hint.font = .systemFont(ofSize: 12, weight: .medium)
        hint.textColor = .labelColor

        let sensTitle = NSTextField(labelWithString: "Aim:")
        sensTitle.font = .systemFont(ofSize: 12)
        sensTitle.textColor = .secondaryLabelColor

        sensitivitySlider.minValue = 0.5
        sensitivitySlider.maxValue = 4.0
        sensitivitySlider.doubleValue = 1.8
        sensitivitySlider.target = self
        sensitivitySlider.action = #selector(sensitivityChanged(_:))
        sensitivitySlider.controlSize = .small
        sensitivitySlider.widthAnchor.constraint(equalToConstant: 96).isActive = true

        sensitivityValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        sensitivityValueLabel.textColor = .secondaryLabelColor
        sensitivityValueLabel.widthAnchor.constraint(equalToConstant: 34).isActive = true

        let resetButton = NSButton(title: "Reset", target: self, action: #selector(resetTapped(_:)))
        resetButton.bezelStyle = .rounded
        resetButton.controlSize = .small

        let doneButton = NSButton(title: "Done", target: self, action: #selector(doneTapped(_:)))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.controlSize = .small

        let stack = NSStackView(views: [hint, sensTitle, sensitivitySlider, sensitivityValueLabel, resetButton, doneButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        toolbar.addSubview(stack)
        addSubview(toolbar)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: toolbar.topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: -7),
            toolbar.centerXAnchor.constraint(equalTo: centerXAnchor),
            toolbar.topAnchor.constraint(equalTo: topAnchor, constant: 12),
        ])
    }

    private func setupToast() {
        toastBox.material = .hudWindow
        toastBox.state = .active
        toastBox.blendingMode = .withinWindow
        toastBox.wantsLayer = true
        toastBox.layer?.cornerRadius = 14
        toastBox.layer?.borderWidth = 1
        toastBox.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        toastBox.translatesAutoresizingMaskIntoConstraints = false
        toastBox.isHidden = true

        toastLabel.font = .systemFont(ofSize: 12, weight: .medium)
        toastLabel.textColor = .labelColor
        toastLabel.translatesAutoresizingMaskIntoConstraints = false

        toastBox.addSubview(toastLabel)
        addSubview(toastBox)
        NSLayoutConstraint.activate([
            toastLabel.leadingAnchor.constraint(equalTo: toastBox.leadingAnchor, constant: 14),
            toastLabel.trailingAnchor.constraint(equalTo: toastBox.trailingAnchor, constant: -14),
            toastLabel.topAnchor.constraint(equalTo: toastBox.topAnchor, constant: 6),
            toastLabel.bottomAnchor.constraint(equalTo: toastBox.bottomAnchor, constant: -6),
            toastBox.centerXAnchor.constraint(equalTo: centerXAnchor),
            toastBox.topAnchor.constraint(equalTo: topAnchor, constant: 12),
        ])
    }

    private func syncControls() {
        guard let profile = keymapper?.profile else { return }
        sensitivitySlider.doubleValue = profile.aimSensitivityX
        sensitivityValueLabel.stringValue = String(format: "%.1f×", profile.aimSensitivityX)
    }

    @objc private func sensitivityChanged(_ sender: NSSlider) {
        let val = (sender.doubleValue * 10).rounded() / 10
        sensitivityValueLabel.stringValue = String(format: "%.1f×", val)
        keymapper?.profile.aimSensitivityX = val
        keymapper?.profile.aimSensitivityY = val
    }

    @objc private func resetTapped(_ sender: Any?) {
        keymapper?.resetProfile()
        syncControls()
        needsDisplay = true
    }

    @objc private func doneTapped(_ sender: Any?) {
        isEditing = false
        onFinishEditing?()
    }

    // MARK: - Coordinate conversion

    private func videoRect() -> CGRect {
        guard frameSize.width > 0, frameSize.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: frameSize, insideRect: bounds)
    }

    private func viewPoint(for normalized: NormalizedPoint, in video: CGRect) -> CGPoint {
        CGPoint(x: video.minX + normalized.x * video.width,
                y: video.minY + normalized.y * video.height)
    }

    private func normalizedPoint(for point: CGPoint, in video: CGRect) -> NormalizedPoint {
        guard video.width > 0, video.height > 0 else { return NormalizedPoint(x: 0.5, y: 0.5) }
        return NormalizedPoint(
            x: (point.x - video.minX) / video.width,
            y: (point.y - video.minY) / video.height
        ).clamped()
    }

    // MARK: - Hit testing & dragging

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEditing else { return nil }
        return super.hitTest(point) ?? self
    }

    override func mouseDown(with event: NSEvent) {
        guard isEditing, let profile = keymapper?.profile else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let video = videoRect()

        // Check buttons first (smallest targets on top).
        for (i, btn) in profile.buttons.enumerated() {
            let center = viewPoint(for: btn.position, in: video)
            if hypot(pt.x - center.x, pt.y - center.y) <= 26 {
                activeDrag = .button(i)
                needsDisplay = true
                return
            }
        }
        let aimPt = viewPoint(for: profile.aimCenter, in: video)
        if hypot(pt.x - aimPt.x, pt.y - aimPt.y) <= 30 {
            activeDrag = .aim
            needsDisplay = true
            return
        }
        let dpadPt = viewPoint(for: profile.dpadCenter, in: video)
        let dpadR = max(44, profile.dpadRadius * video.height)
        if hypot(pt.x - dpadPt.x, pt.y - dpadPt.y) <= dpadR {
            activeDrag = .dpad
            needsDisplay = true
            return
        }
        activeDrag = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEditing, let target = activeDrag, let keymapper else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let norm = normalizedPoint(for: pt, in: videoRect())
        switch target {
        case .dpad:
            keymapper.profile.dpadCenter = norm
        case .aim:
            keymapper.profile.aimCenter = norm
        case .button(let index):
            if index < keymapper.profile.buttons.count {
                keymapper.profile.buttons[index].position = norm
            }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        activeDrag = nil
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard isEditing, let profile = keymapper?.profile, let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Subtle dark scrim so the mapped controls stand out against the live game HUD.
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.24).cgColor)
        ctx.fill(bounds)

        let video = videoRect()
        drawDpad(profile: profile, in: video, ctx: ctx)
        drawAimAnchor(profile: profile, in: video, ctx: ctx)
        for (i, btn) in profile.buttons.enumerated() {
            drawButton(btn, selected: activeDrag == .button(i), in: video, ctx: ctx)
        }
    }

    private func drawDpad(profile: KeymapProfile, in video: CGRect, ctx: CGContext) {
        let center = viewPoint(for: profile.dpadCenter, in: video)
        let r = max(42, profile.dpadRadius * video.height)
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        let selected = (activeDrag == .dpad)
        let accent = NSColor(calibratedRed: 0x3D / 255.0, green: 0xDC / 255.0, blue: 0x84 / 255.0, alpha: 1)

        ctx.saveGState()
        ctx.setFillColor(accent.withAlphaComponent(selected ? 0.30 : 0.18).cgColor)
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor(accent.withAlphaComponent(selected ? 1.0 : 0.85).cgColor)
        ctx.setLineWidth(selected ? 3 : 2)
        ctx.strokeEllipse(in: rect)
        ctx.restoreGState()

        let labels: [(String, CGFloat, CGFloat)] = [
            ("W", 0, -r * 0.62),
            ("S", 0, r * 0.62),
            ("A", -r * 0.62, 0),
            ("D", r * 0.62, 0),
        ]
        for (text, dx, dy) in labels {
            drawCenteredText(text, at: CGPoint(x: center.x + dx, y: center.y + dy),
                             font: .systemFont(ofSize: 13, weight: .bold), color: .white)
        }
        drawCenteredText("MOVE", at: center, font: .systemFont(ofSize: 9, weight: .semibold),
                         color: NSColor.white.withAlphaComponent(0.85))
    }

    private func drawAimAnchor(profile: KeymapProfile, in video: CGRect, ctx: CGContext) {
        let center = viewPoint(for: profile.aimCenter, in: video)
        let r: CGFloat = 26
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        let selected = (activeDrag == .aim)
        let sky = NSColor.systemCyan

        ctx.saveGState()
        ctx.setFillColor(sky.withAlphaComponent(selected ? 0.34 : 0.22).cgColor)
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor(sky.withAlphaComponent(selected ? 1.0 : 0.9).cgColor)
        ctx.setLineWidth(selected ? 3 : 2)
        ctx.strokeEllipse(in: rect)

        // Crosshair ticks
        ctx.move(to: CGPoint(x: center.x - r - 6, y: center.y))
        ctx.addLine(to: CGPoint(x: center.x - r + 6, y: center.y))
        ctx.move(to: CGPoint(x: center.x + r - 6, y: center.y))
        ctx.addLine(to: CGPoint(x: center.x + r + 6, y: center.y))
        ctx.move(to: CGPoint(x: center.x, y: center.y - r - 6))
        ctx.addLine(to: CGPoint(x: center.x, y: center.y - r + 6))
        ctx.move(to: CGPoint(x: center.x, y: center.y + r - 6))
        ctx.addLine(to: CGPoint(x: center.x, y: center.y + r + 6))
        ctx.strokePath()
        ctx.restoreGState()

        drawCenteredText("AIM", at: center, font: .systemFont(ofSize: 11, weight: .bold), color: .white)
    }

    private func drawButton(_ button: KeymapButton, selected: Bool, in video: CGRect, ctx: CGContext) {
        let center = viewPoint(for: button.position, in: video)
        let r: CGFloat = 21
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(selected ? 0.78 : 0.62).cgColor)
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor((selected ? NSColor.controlAccentColor : NSColor.white.withAlphaComponent(0.85)).cgColor)
        ctx.setLineWidth(selected ? 3 : 1.75)
        ctx.strokeEllipse(in: rect)
        ctx.restoreGState()

        let fontSize: CGFloat = button.badge.count > 3 ? 10 : 12
        drawCenteredText(button.badge, at: center, font: .systemFont(ofSize: fontSize, weight: .bold), color: .white)
        drawCenteredText(button.title, at: CGPoint(x: center.x, y: center.y + r + 9),
                         font: .systemFont(ofSize: 10, weight: .medium),
                         color: NSColor.white.withAlphaComponent(0.9))
    }

    private func drawCenteredText(_ text: String, at point: CGPoint, font: NSFont, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let rect = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                          width: size.width, height: size.height)
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }
}
