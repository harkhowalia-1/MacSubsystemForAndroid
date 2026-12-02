// Mac Android Subsystem - Multi-touch keyboard & mouse-look keymapper for
// Android games (BlueStacks-style FPS Game Controls).
//
// Translates desktop input into simultaneous Android touchscreen fingers:
//   - WASD (+ Shift to sprint) -> virtual left joystick drag (pointer 1)
//   - Locked mouse/touchpad deltas -> right-screen camera pan drag (pointer 2),
//     automatically re-centering at the aim zone boundary for endless 360° turn
//   - Left/Right click & action keys (Space, C, R, 1, 2, G) -> simultaneous
//     multi-touch button presses (pointers 100+)
//
// Positions are stored normalized (0...1) per Android app in UserDefaults so
// layouts survive window resizing and DPI changes.
//
// Licensed under the GNU General Public License v3 or later.

import AppKit
import Carbon.HIToolbox

struct NormalizedPoint: Codable, Equatable, Sendable {
    var x: Double
    var y: Double

    func clamped(minX: Double = 0.02, maxX: Double = 0.98,
                 minY: Double = 0.02, maxY: Double = 0.98) -> NormalizedPoint {
        NormalizedPoint(x: max(minX, min(maxX, x)), y: max(minY, min(maxY, y)))
    }
}

enum KeymapTrigger: Codable, Equatable, Hashable, Sendable {
    case key(Int)
    case leftClick
    case rightClick
}

struct KeymapButton: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var badge: String
    var trigger: KeymapTrigger
    var position: NormalizedPoint
}

struct KeymapProfile: Codable, Equatable, Sendable {
    var dpadCenter: NormalizedPoint
    /// Joystick throw radius as a fraction of the Android frame height.
    var dpadRadius: Double
    /// Multiplier applied to forward movement when Shift is held (enters sprint lock).
    var sprintMultiplier: Double
    /// Anchor point on the right half of the screen where camera-pan drags start.
    var aimCenter: NormalizedPoint
    /// Android pixels per macOS mouse/touchpad delta point.
    var aimSensitivityX: Double
    var aimSensitivityY: Double
    var buttons: [KeymapButton]

    /// Default FPS layout aligned with standard mobile shooters (Call of Duty Mobile, etc.).
    static let defaultFPS = KeymapProfile(
        dpadCenter: NormalizedPoint(x: 0.16, y: 0.72),
        dpadRadius: 0.11,
        sprintMultiplier: 1.55,
        aimCenter: NormalizedPoint(x: 0.64, y: 0.46),
        aimSensitivityX: 1.8,
        aimSensitivityY: 1.8,
        buttons: [
            KeymapButton(id: "fire", title: "Fire", badge: "LMB", trigger: .leftClick,
                         position: NormalizedPoint(x: 0.86, y: 0.74)),
            KeymapButton(id: "ads", title: "Aim / Scope", badge: "RMB", trigger: .rightClick,
                         position: NormalizedPoint(x: 0.90, y: 0.54)),
            KeymapButton(id: "jump", title: "Jump", badge: "Space", trigger: .key(kVK_Space),
                         position: NormalizedPoint(x: 0.94, y: 0.65)),
            KeymapButton(id: "crouch", title: "Crouch", badge: "C", trigger: .key(kVK_ANSI_C),
                         position: NormalizedPoint(x: 0.89, y: 0.86)),
            KeymapButton(id: "reload", title: "Reload", badge: "R", trigger: .key(kVK_ANSI_R),
                         position: NormalizedPoint(x: 0.76, y: 0.85)),
            KeymapButton(id: "weapon1", title: "Weapon 1", badge: "1", trigger: .key(kVK_ANSI_1),
                         position: NormalizedPoint(x: 0.44, y: 0.89)),
            KeymapButton(id: "weapon2", title: "Weapon 2", badge: "2", trigger: .key(kVK_ANSI_2),
                         position: NormalizedPoint(x: 0.56, y: 0.89)),
            KeymapButton(id: "grenade", title: "Grenade", badge: "G", trigger: .key(kVK_ANSI_G),
                         position: NormalizedPoint(x: 0.68, y: 0.89)),
        ]
    )

    private static let storageKey = "touchKeymap.profile.v1"

    static func load(from defaults: UserDefaults = .standard) -> KeymapProfile {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(KeymapProfile.self, from: data) else {
            return .defaultFPS
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    static func reset(in defaults: UserDefaults = .standard) -> KeymapProfile {
        defaults.removeObject(forKey: storageKey)
        return .defaultFPS
    }
}

/// Stateful multi-touch keymapper driven by `AndroidDisplayView` input events.
@MainActor
final class TouchKeymapper {
    typealias TouchSink = (_ action: ScrcpySession.TouchAction, _ x: Int, _ y: Int, _ pointer: UInt64, _ pressure: Float) -> Void

    static let dpadPointerID: UInt64 = 1
    static let aimPointerID: UInt64 = 2
    static let buttonPointerBase: UInt64 = 100

    var profile: KeymapProfile {
        didSet { profile.save() }
    }

    /// True while Game Controls are enabled for this window (Tab toggles aim lock; Esc unlocks).
    private(set) var enabled = false
    /// True while the macOS cursor is captured/hidden for 360° FPS mouse-look.
    private(set) var aimLocked = false
    /// Called whenever `enabled` or `aimLocked` changes.
    var onStateChange: ((_ enabled: Bool, _ aimLocked: Bool) -> Void)?

    private var sink: TouchSink?
    private var frameSize = CGSize(width: 1, height: 1)

    // Virtual D-pad state
    private var heldMovementKeys: Set<Int> = []
    private var shiftHeld = false
    private var dpadDown = false
    private var dpadLastPoint = (0, 0)

    // Virtual Aim-pan state
    private var aimDown = false
    private var aimX: Double = 0
    private var aimY: Double = 0
    private var aimIdleWork: DispatchWorkItem?
    private static let aimIdleLiftDelay: TimeInterval = 0.22

    // Mapped action buttons state
    private var activeButtons: [String: (pointer: UInt64, x: Int, y: Int)] = [:]

    // Balanced cursor hide/associate guard
    private var cursorHidden = false

    init(profile: KeymapProfile = .load()) {
        self.profile = profile
    }

    func configure(frameSize: CGSize, sink: @escaping TouchSink) {
        self.frameSize = frameSize
        self.sink = sink
    }

    func updateFrameSize(_ size: CGSize) {
        self.frameSize = size
    }

    /// Enable or disable Game Controls. Enabling immediately enters FPS Aim mode;
    /// disabling releases all virtual fingers and restores the Mac cursor.
    func setEnabled(_ enable: Bool, lockCursorIn view: NSView? = nil) {
        guard enable != enabled else {
            if enable && !aimLocked, let view { setAimLocked(true, in: view) }
            return
        }
        enabled = enable
        if enable {
            setAimLocked(true, in: view)
        } else {
            releaseAllInputs()
            unlockCursor()
            onStateChange?(enabled, aimLocked)
        }
    }

    /// Toggle cursor-locked FPS Aim mode without turning off Game Controls.
    func toggleAimLock(in view: NSView?) {
        guard enabled else { return }
        setAimLocked(!aimLocked, in: view)
    }

    func setAimLocked(_ lock: Bool, in view: NSView?) {
        guard lock != aimLocked else { return }
        if lock {
            aimLocked = true
            lockCursor(in: view)
        } else {
            releaseAllInputs()
            unlockCursor()
        }
        onStateChange?(enabled, aimLocked)
    }

    /// Safely release every active touch and restore the system cursor (called on focus loss / close).
    func suspendForFocusLoss() {
        releaseAllInputs()
        if aimLocked {
            unlockCursor()
            onStateChange?(enabled, aimLocked)
        }
    }

    func resetProfile() {
        releaseAllInputs()
        profile = KeymapProfile.reset()
    }

    // MARK: - Keyboard handling

    /// Returns true if the keyDown event was consumed by Game Controls.
    func handleKeyDown(_ event: NSEvent, in view: NSView?) -> Bool {
        guard enabled else { return false }
        let code = Int(event.keyCode)
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Never intercept Command shortcuts (⌘Q, ⌘W, ⌘G, ⌘C, etc.).
        if mods.contains(.command) { return false }

        // Escape always releases cursor lock immediately so the user is never trapped.
        if code == kVK_Escape {
            if aimLocked {
                setAimLocked(false, in: view)
                return true
            }
            return false
        }

        // Tab toggles FPS Aim Lock on/off (works identically on all MacBook keyboards).
        if code == kVK_Tab {
            if !event.isARepeat {
                toggleAimLock(in: view)
            }
            return true
        }

        // When cursor is unlocked (menus/chat), let normal keyboard input pass through.
        guard aimLocked else { return false }

        if Self.isMovementKey(code) {
            if !event.isARepeat {
                heldMovementKeys.insert(code)
                updateDpad()
            }
            return true
        }

        if let (index, button) = button(for: .key(code)) {
            if !event.isARepeat {
                pressButton(button, index: index)
            }
            return true
        }

        return false
    }

    /// Returns true if the keyUp event was consumed by Game Controls.
    func handleKeyUp(_ event: NSEvent) -> Bool {
        guard enabled else { return false }
        let code = Int(event.keyCode)

        if code == kVK_Tab { return true }

        if Self.isMovementKey(code) {
            if heldMovementKeys.remove(code) != nil {
                updateDpad()
            }
            return true
        }

        if let (_, button) = button(for: .key(code)), activeButtons[button.id] != nil {
            releaseButton(id: button.id)
            return true
        }

        return aimLocked && button(for: .key(code)) != nil
    }

    func handleFlagsChanged(_ event: NSEvent) {
        let nowShift = event.modifierFlags.contains(.shift)
        guard nowShift != shiftHeld else { return }
        shiftHeld = nowShift
        if enabled && aimLocked && dpadDown {
            updateDpad()
        }
    }

    // MARK: - Mouse / Touchpad handling

    /// Returns true if the mouse event was consumed by FPS Aim Mode.
    func handleMouseDown(right: Bool) -> Bool {
        guard enabled, aimLocked else { return false }
        let trigger: KeymapTrigger = right ? .rightClick : .leftClick
        if let (index, button) = button(for: trigger) {
            pressButton(button, index: index)
        }
        return true
    }

    func handleMouseUp(right: Bool) -> Bool {
        guard enabled, aimLocked else { return false }
        let trigger: KeymapTrigger = right ? .rightClick : .leftClick
        if let (_, button) = button(for: trigger) {
            releaseButton(id: button.id)
        }
        return true
    }

    /// Converts raw mouse/touchpad delta movement into a smooth right-side touch drag.
    /// Must be called for mouseMoved, mouseDragged, rightMouseDragged, and otherMouseDragged
    /// so aiming stays smooth while holding Fire or ADS.
    func handleMouseDelta(dx: CGFloat, dy: CGFloat) -> Bool {
        guard enabled, aimLocked else { return false }
        guard dx != 0 || dy != 0 else { return true }
        applyAimDelta(dx: Double(dx), dy: Double(dy))
        return true
    }

    // MARK: - Virtual D-Pad (Pointer 1)

    private static func isMovementKey(_ keyCode: Int) -> Bool {
        keyCode == kVK_ANSI_W || keyCode == kVK_ANSI_A || keyCode == kVK_ANSI_S || keyCode == kVK_ANSI_D
    }

    private func updateDpad() {
        let w = Double(frameSize.width), h = Double(frameSize.height)
        guard w > 1, h > 1 else { return }

        var vx = 0.0
        var vy = 0.0
        if heldMovementKeys.contains(kVK_ANSI_A) { vx -= 1 }
        if heldMovementKeys.contains(kVK_ANSI_D) { vx += 1 }
        if heldMovementKeys.contains(kVK_ANSI_W) { vy -= 1 }
        if heldMovementKeys.contains(kVK_ANSI_S) { vy += 1 }

        if vx == 0 && vy == 0 {
            if dpadDown {
                dpadDown = false
                sink?(.up, dpadLastPoint.0, dpadLastPoint.1, Self.dpadPointerID, 0)
            }
            return
        }

        let len = hypot(vx, vy)
        vx /= len
        vy /= len

        let baseRadius = profile.dpadRadius * h
        let radiusX = baseRadius
        let radiusY = (shiftHeld && vy < -0.5) ? baseRadius * profile.sprintMultiplier : baseRadius

        let cx = clampPixel(profile.dpadCenter.x * w, max: w - 1)
        let cy = clampPixel(profile.dpadCenter.y * h, max: h - 1)
        let tx = clampPixel(profile.dpadCenter.x * w + vx * radiusX, max: w - 1)
        let ty = clampPixel(profile.dpadCenter.y * h + vy * radiusY, max: h - 1)

        if !dpadDown {
            // Anchor at the joystick center first so floating touch joysticks register the origin cleanly.
            dpadDown = true
            sink?(.down, cx, cy, Self.dpadPointerID, 1)
        }
        dpadLastPoint = (tx, ty)
        sink?(.move, tx, ty, Self.dpadPointerID, 1)
    }

    // MARK: - Virtual Aim Pan (Pointer 2)

    private func applyAimDelta(dx: Double, dy: Double) {
        let w = Double(frameSize.width), h = Double(frameSize.height)
        guard w > 1, h > 1 else { return }

        let anchorX = profile.aimCenter.x * w
        let anchorY = profile.aimCenter.y * h
        let minX = w * 0.40, maxX = w * 0.94
        let minY = h * 0.14, maxY = h * 0.86

        let stepX = dx * profile.aimSensitivityX
        let stepY = dy * profile.aimSensitivityY

        if !aimDown {
            aimDown = true
            aimX = anchorX
            aimY = anchorY
            sink?(.down, clampPixel(aimX, max: w - 1), clampPixel(aimY, max: h - 1), Self.aimPointerID, 1)
        }

        var nextX = aimX + stepX
        var nextY = aimY + stepY

        // Seamless edge re-center for continuous 360° camera rotation.
        if nextX < minX || nextX > maxX || nextY < minY || nextY > maxY {
            sink?(.up, clampPixel(aimX, max: w - 1), clampPixel(aimY, max: h - 1), Self.aimPointerID, 0)
            aimX = anchorX
            aimY = anchorY
            sink?(.down, clampPixel(aimX, max: w - 1), clampPixel(aimY, max: h - 1), Self.aimPointerID, 1)
            nextX = max(minX, min(maxX, anchorX + stepX))
            nextY = max(minY, min(maxY, anchorY + stepY))
        }

        aimX = nextX
        aimY = nextY
        sink?(.move, clampPixel(aimX, max: w - 1), clampPixel(aimY, max: h - 1), Self.aimPointerID, 1)

        scheduleAimIdleLift()
    }

    private func scheduleAimIdleLift() {
        aimIdleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.liftAimFinger()
        }
        aimIdleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.aimIdleLiftDelay, execute: work)
    }

    private func liftAimFinger() {
        aimIdleWork?.cancel()
        aimIdleWork = nil
        guard aimDown else { return }
        aimDown = false
        let w = Double(frameSize.width), h = Double(frameSize.height)
        sink?(.up, clampPixel(aimX, max: max(1, w - 1)), clampPixel(aimY, max: max(1, h - 1)), Self.aimPointerID, 0)
    }

    // MARK: - Action Buttons (Pointers 100+)

    private func button(for trigger: KeymapTrigger) -> (Int, KeymapButton)? {
        for (i, b) in profile.buttons.enumerated() where b.trigger == trigger {
            return (i, b)
        }
        return nil
    }

    private func pressButton(_ button: KeymapButton, index: Int) {
        guard activeButtons[button.id] == nil else { return }
        let w = Double(frameSize.width), h = Double(frameSize.height)
        guard w > 1, h > 1 else { return }
        let px = clampPixel(button.position.x * w, max: w - 1)
        let py = clampPixel(button.position.y * h, max: h - 1)
        let ptr = Self.buttonPointerBase + UInt64(index)
        activeButtons[button.id] = (ptr, px, py)
        sink?(.down, px, py, ptr, 1)
    }

    private func releaseButton(id: String) {
        guard let active = activeButtons.removeValue(forKey: id) else { return }
        sink?(.up, active.x, active.y, active.pointer, 0)
    }

    // MARK: - Cleanup & Cursor Lock

    func releaseAllInputs() {
        heldMovementKeys.removeAll()
        if dpadDown {
            dpadDown = false
            sink?(.up, dpadLastPoint.0, dpadLastPoint.1, Self.dpadPointerID, 0)
        }
        liftAimFinger()
        let remaining = activeButtons
        activeButtons.removeAll()
        for (_, active) in remaining {
            sink?(.up, active.x, active.y, active.pointer, 0)
        }
    }

    private func lockCursor(in view: NSView?) {
        if let view, let window = view.window {
            let rectInWindow = view.convert(view.bounds, to: nil)
            let rectOnScreen = window.convertToScreen(rectInWindow)
            if let primaryHeight = NSScreen.screens.first?.frame.height {
                // CGWarpMouseCursorPosition uses top-left origin on the primary screen.
                let cgPoint = CGPoint(x: rectOnScreen.midX, y: primaryHeight - rectOnScreen.midY)
                CGWarpMouseCursorPosition(cgPoint)
            }
        }
        CGAssociateMouseAndMouseCursorPosition(0)
        if !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        }
    }

    private func unlockCursor() {
        aimLocked = false
        CGAssociateMouseAndMouseCursorPosition(1)
        if cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
    }

    private func clampPixel(_ value: Double, max upper: Double) -> Int {
        Int(Swift.max(0.0, Swift.min(upper, value.rounded())))
    }
}
