import SwiftUI
import UIKit
import GameController

/// What this device is, for what the app says and suggests.
enum Device {
    static let isPad = UIDevice.current.userInterfaceIdiom == .pad
    static let name = isPad ? "iPad" : "iPhone"
    /// How much memory leaves this device room for iOS.
    static var suggestedRAMGB: Int {
        let mb = ProcessInfo.processInfo.physicalMemory >> 20
        return mb >= 14_000 ? 8 : mb >= 10_000 ? 6 : mb >= 7_000 ? 4 : mb >= 5_000 ? 3 : 2
    }
}

/// A physical keyboard. iOS and the guest's USB keyboard use the same HID codes for each key.
enum HardwareKeys {
    private static var held: Set<UInt8> = []
    private static var lastKey: CFTimeInterval = 0
    private static var pressed = 0

    /// With the on-screen keyboard's view holding the keyboard, iOS may also offer a hardware key as
    /// text, and again as it repeats. Linux has the key already, and repeats it itself.
    static var keyJustPressed: Bool {
        held.contains { $0 < 0xe0 } || CACurrentMediaTime() - lastKey < 0.1
    }

    /// Sends the presses that are keys, and returns the rest.
    static func send(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
        var rest = Set<UIPress>()
        // A chord can arrive in one unordered Set. Press modifiers first and
        // release them last so Linux sees the intended shortcut.
        let ordered = presses.sorted { a, b in
            let aCode = a.key?.keyCode.rawValue ?? 0
            let bCode = b.key?.keyCode.rawValue ?? 0
            let aModifier = (0xe0...0xe7).contains(aCode)
            let bModifier = (0xe0...0xe7).contains(bCode)
            if aModifier != bModifier { return down ? aModifier : !aModifier }
            return aCode < bCode
        }
        for press in ordered {
            guard let raw = press.key?.keyCode.rawValue, raw >= 0x04, raw <= 0xe7 else {
                rest.insert(press)
                continue
            }
            let usage = UInt8(raw)
            if down {
                // How many, never which: the log must not hold what is typed.
                pressed += 1
                if [1, 10, 100, 1000].contains(pressed) { HengeLog.log("input", "hardware keys pressed so far: \(pressed)") }
            }
            if down ? held.insert(usage).inserted : held.remove(usage) != nil {
                if down { ScrollPhysics.haltAll() }
                henge_vm_key_hid(usage, down ? 1 : 0)
            }
            guard usage < 0xe0 else { continue }
            lastKey = CACurrentMediaTime()
            if !down { StickyKeys.shared.releaseAll() } // one key after a tap on Ctrl, Alt or Super
        }
        return rest
    }

    /// iPadOS can keep a key's release when it takes over, as it does for ⌘-Tab: Linux must not
    /// go on thinking the key is down.
    static func releaseAll() {
        for usage in held.sorted() { henge_vm_key_hid(usage, 0) }
        held.removeAll()
    }
}

/// Asks iPadOS to hand the pointer over, so a trackpad or mouse drives only the guest's pointer. It does
/// that only for an app filling the screen. SwiftUI has no way to ask, so the answer is added to the
/// class of the window's root view controller, which is who iPadOS asks.
enum PointerLock {
    private static var wanted = false
    private static var patched: Set<ObjectIdentifier> = []

    static func set(_ on: Bool) {
        wanted = on
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for window in windows {
            guard let root = window.rootViewController else { continue }
            let kind: AnyClass = type(of: root)
            if patched.insert(ObjectIdentifier(kind)).inserted {
                let answer: @convention(block) (UIViewController) -> Bool = { vc in wanted && fillsScreen(vc.viewIfLoaded?.window) }
                class_replaceMethod(kind, #selector(getter: UIViewController.prefersPointerLocked), imp_implementationWithBlock(answer), "B@:")
            }
            root.setNeedsUpdateOfPrefersPointerLocked()
            if window.isKeyWindow {
                let ask = on && fillsScreen(window)
                if ask != lastAsked {
                    lastAsked = ask
                    HengeLog.log("input", "pointer lock \(ask ? "asked for" : "not asked for"): window \(Int(window.bounds.width))x\(Int(window.bounds.height)) of \(Int(window.screen.bounds.width))x\(Int(window.screen.bounds.height))")
                }
            }
        }
    }
    private static var lastAsked: Bool?

    /// Only an app that fills the screen asks for the lock. In a Stage Manager window iPadOS can grant it and still
    /// move its hidden pointer to the screen's edges, bringing out the stage strip and the dock at every move; there
    /// Linux's pointer follows the iPad's instead.
    static func fillsScreen(_ window: UIWindow?) -> Bool {
        guard let window else { return false }
        let mine = window.bounds.size, screen = window.screen.bounds.size
        return abs(mine.width - screen.width) < 1 && abs(mine.height - screen.height) < 1
    }

    /// Whether iPadOS has the pointer locked to the app right now.
    static var isLocked: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .contains { $0.activationState == .foregroundActive && $0.pointerLockState?.isLocked == true }
    }
}

/// A Magic Keyboard's trackpad or a mouse. GameController supplies raw
/// motion while captured. The desktop tracks UIKit positions when unlocked.
final class HardwareMouse {
    static let shared = HardwareMouse()
    static let speedKey = "henge.mouse.speed"
    static let reverseKey = "henge.mouse.reverse"
    static let scrollSpeedKey = "henge.mouse.scrollSpeed"

    private var observers: [NSObjectProtocol] = []
    private var mice: [GCMouse] = []
    /// For the log: motion reports from GameController, the steps of it sent to Linux, and button changes, since
    /// the session started; and the moves at the last pointer lock change, to say whether any came in between.
    private(set) var movesIn = 0, stepsOut = 0, buttonsIn = 0
    private var movesAtLockChange = 0, buttonsAtLockChange = 0
    private var buttons = PhysicalMouseButtons(swapsRightAndMiddle: false)
    private var buttonsLogged = 0
    private var motion = PhysicalMouseMotion()
    private var speed: Float = 1
    private(set) var scrollScale: Float = 1
    /// nil when Linux is off. An unlocked iPad uses only the UIKit events over
    /// the desktop, so a click on the controls stays in the app.
    private(set) var archPointer: ArchPointer?
    private var captureArch = false
    private var archButtons: UIEvent.ButtonMask = []
    private var scrollRest: DispatchWorkItem?
    private var scrolling = false
    /// Click steadying. Pressing a trackpad rolls the finger a little, and iPadOS reports that as motion just
    /// before, during and after the press. The steps sent lately, to take back at a
    /// press, and the motion held back while a button is down, until it is clearly a drag.
    private var recentSteps: [(t: CFTimeInterval, x: Int32, y: Int32)] = []
    private var heldSteps: [(x: Int32, y: Int32)] = []
    private var heldX: Int32 = 0, heldY: Int32 = 0
    private var dragging = false
    private static let undoWindow: CFTimeInterval = 0.06
    private static let undoLimit: Int32 = 6   // pixels: more than this before a press was meant
    private static let dragStart: Int32 = 8   // pixels with a button down before it counts as a drag

    func start() {
        guard observers.isEmpty else { PointerLock.set(captureArch); return }
        archPointer = .inactive
        captureArch = false
        let defaults = UserDefaults.standard
        let configuredSpeed = defaults.float(forKey: Self.speedKey)
        speed = (0.5...3).contains(configuredSpeed) ? configuredSpeed : 1
        updateScrollSettings()
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateScrollSettings()
        })
        releaseButtons()
        let swapButtons = defaults.bool(forKey: PhysicalMouseButtons.swapKey)
        buttons = PhysicalMouseButtons(swapsRightAndMiddle: swapButtons)
        buttonsLogged = 0
        HengeLog.log("input", "physical mouse: swap right/middle \(swapButtons ? "on" : "off")")
        GCMouse.mice().forEach(attach)
        observers.append(NotificationCenter.default.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] note in
            if let mouse = note.object as? GCMouse { self?.attach(mouse) }
            if self?.captureArch == true { PointerLock.set(true) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .GCMouseDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let self, let mouse = note.object as? GCMouse else { return }
            self.releaseButtons()
            self.mice.removeAll { $0 === mouse }
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { [weak self] note in
            // The scene comes in the user info: the notification's object isn't it.
            let scene = note.userInfo?[UIPointerLockState.sceneUserInfoKey] as? UIScene
            let locked = scene?.pointerLockState?.isLocked ?? false
            guard let self else { return }
            HengeLog.log("input", "pointer lock: \(locked ? "on" : "off") (\(self.mice.count) mice; since the last change \(self.movesIn - self.movesAtLockChange) moves, \(self.buttonsIn - self.buttonsAtLockChange) button changes)")
            self.movesAtLockChange = self.movesIn
            self.buttonsAtLockChange = self.buttonsIn
            self.updateArchPointer(active: self.archPointer != .inactive)
            // The lock changes how iPadOS hands the trackpad over: take up any mouse it presents anew.
            self.refresh()
        })
        PointerLock.set(false)
    }

    func focusArch(active: Bool, capture: Bool) {
        guard archPointer != nil else { return }
        captureArch = active && capture
        PointerLock.set(captureArch)
        updateArchPointer(active: active)
    }

    private func updateArchPointer(active: Bool) {
        guard let archPointer else { return }
        // Stop sending raw buttons as soon as the controls appear, even
        // if the system only releases its lock on the following frame.
        let next = ArchPointer.mode(active: active, isPad: Device.isPad, locked: captureArch && PointerLock.isLocked)
        guard next != archPointer else { return }
        releaseButtons()
        self.archPointer = next
        HengeLog.log("input", "pointer \(next.rawValue), capture requested \(captureArch)")
    }

    /// A UIKit press supplies the position and button mask together.
    /// Route changes, cancelled presses and disconnects also release it.
    func archButtonMask(_ mask: UIEvent.ButtonMask) {
        guard archPointer == .absolute else { return }
        let changed = archButtons.symmetricDifference(mask)
        archButtons = mask
        for i in 0..<3 where changed.contains(.button(i + 1)) {
            button(Int32(i), mask.contains(.button(i + 1)), absolute: true)
        }
    }

    /// Back in front, or the pointer lock changed: attach any mouse GameController has now that this hasn't seen (its
    /// connect notice can go by while the app is in the background), and set every mouse's handlers again.
    func refresh() {
        guard !observers.isEmpty else { return }
        let before = mice.count
        mice.removeAll { mouse in !GCMouse.mice().contains { $0 === mouse } }
        let gone = before - mice.count
        let current = GCMouse.mice()
        var added = 0
        for mouse in current where !mice.contains(where: { $0 === mouse }) {
            attach(mouse)
            added += 1
        }
        for mouse in mice { bind(mouse) }
        if added > 0 || gone > 0 {
            HengeLog.log("input", "mice: \(added) new, \(gone) gone, \(mice.count) attached")
            if gone > 0 { releaseButtons() }
        }
    }

    func stop() {
        captureArch = false
        PointerLock.set(false)
        releaseButtons()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        for mouse in mice {
            guard let input = mouse.mouseInput else { continue }
            input.mouseMovedHandler = nil
            input.leftButton.pressedChangedHandler = nil
            input.rightButton?.pressedChangedHandler = nil
            input.middleButton?.pressedChangedHandler = nil
            input.scroll.xAxis.valueChangedHandler = nil
            input.scroll.yAxis.valueChangedHandler = nil
        }
        mice.removeAll()
        archPointer = nil
    }

    func releaseButtons() {
        archButtons = []
        motion = PhysicalMouseMotion()
        for button in buttons.releaseAll() { henge_vm_mouse_button(button, 0) }
        recentSteps.removeAll()
        resetDrag()
    }

    private func attach(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput, !mice.contains(where: { $0 === mouse }) else { return }
        mice.append(mouse)
        HengeLog.log("input", "mouse: \(mouse.vendorName ?? "?"), right button \(input.rightButton != nil), middle \(input.middleButton != nil)")
        bind(mouse)
    }

    private func bind(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = { [weak self] _, dx, dy in self?.moved(dx, dy) }
        input.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(0, pressed) }
        input.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(1, pressed) }
        input.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in self?.button(2, pressed) }
        // The combined callback carries the previous value of the other axis.
        // Each axis callback identifies the delta that actually belongs to this sample.
        input.scroll.xAxis.valueChangedHandler = { [weak self] _, value in self?.scrolled(dx: 0, dy: value) }
        input.scroll.yAxis.valueChangedHandler = { [weak self] _, value in self?.scrolled(dx: value, dy: 0) }
    }

    /// Only accept raw deltas when UIKit isn't already positioning the guest pointer.
    private func moved(_ dx: Float, _ dy: Float) {
        movesIn += 1
        guard archPointer == .relative,
              let (x, y) = motion.move(dx, dy, speed: speed) else { return }
        step(x, y)
    }

    private func step(_ x: Int32, _ y: Int32) {
        if !buttons.held.isEmpty && !dragging {
            heldSteps.append((x, y))
            heldX += x
            heldY += y
            guard max(abs(heldX), abs(heldY)) > Self.dragStart else { return }
            // A drag after all: the held motion goes now, in the steps it came in.
            dragging = true
            for held in heldSteps { henge_vm_mouse_move(held.x, held.y) }
            stepsOut += heldSteps.count
            heldSteps.removeAll()
            return
        }
        let now = CACurrentMediaTime()
        recentSteps.append((now, x, y))
        recentSteps.removeAll { now - $0.t > Self.undoWindow }
        henge_vm_mouse_move(x, y)
        stepsOut += 1
    }

    /// At a press: take back the last few steps if they add up to only a nudge, the finger rolling as it pressed.
    /// Sent back step by step, newest first, so Linux's pointer acceleration treats them the same as on the way.
    private func steadyForPress() {
        let now = CACurrentMediaTime()
        let nudge = recentSteps.filter { now - $0.t <= Self.undoWindow }
        recentSteps.removeAll()
        let sumX = nudge.reduce(Int32(0)) { $0 + $1.x }, sumY = nudge.reduce(Int32(0)) { $0 + $1.y }
        guard !nudge.isEmpty, max(abs(sumX), abs(sumY)) <= Self.undoLimit else { return }
        for back in nudge.reversed() { henge_vm_mouse_move(-back.x, -back.y) }
    }

    private func button(_ physicalButton: Int32, _ pressed: Bool, absolute: Bool = false) {
        guard archPointer == (absolute ? .absolute : .relative) else { return }
        buttonsIn += 1
        let wasUp = buttons.held.isEmpty
        guard let guestButton = buttons.event(physicalButton, pressed: pressed) else { return }
        if buttonsLogged < 32 {
            buttonsLogged += 1
            HengeLog.log("input", "physical mouse button: raw=\(physicalButton) guest=\(guestButton) \(pressed ? "down" : "up")")
        }
        if pressed && wasUp {
            resetDrag()
            if archPointer == .relative { steadyForPress() }
        } else if !pressed && buttons.held.isEmpty {
            recentSteps.removeAll()
            resetDrag()
        }
        henge_vm_mouse_button(guestButton, pressed ? 1 : 0)
        if !pressed { StickyKeys.shared.releaseAll() }
    }

    private func resetDrag() {
        dragging = false
        heldSteps.removeAll()
        heldX = 0
        heldY = 0
    }

    private func updateScrollSettings() {
        let defaults = UserDefaults.standard
        let configured = defaults.object(forKey: Self.scrollSpeedKey) == nil
            ? 0.3 : defaults.double(forKey: Self.scrollSpeedKey)
        let scale = Float(configured.isFinite ? min(max(configured, 0.1), 1.5) : 0.3)
        scrollScale = (defaults.bool(forKey: Self.reverseKey) ? -scale : scale) / 0.3
    }

    private func scrolled(dx: Float, dy: Float) {
        guard dx != 0 || dy != 0, archPointer == .relative else { return }
        // GameController counts in its own units, about twelve pixels each.
        scroll(by: Double(dx * scrollScale * 12), Double(dy * scrollScale * 12))
        restScroll()
    }

    func scroll(by x: Double, _ y: Double) {
        scrollRest?.cancel()
        scrollRest = nil
        scrolling = true
        henge_vm_scroll_by(x, y)
    }

    /// Programs add their own momentum to a stop that follows closely on a distance. The iPad has already added its.
    func restScroll() {
        scrollRest?.cancel()
        let rest = DispatchWorkItem { [weak self] in self?.stopScroll() }
        scrollRest = rest
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: rest)
    }

    /// Until this, Linux keeps the scrolling in the window where it began.
    func stopScroll() {
        scrollRest?.cancel()
        scrollRest = nil
        guard scrolling else { return }
        scrolling = false
        henge_vm_scroll_stop()
    }
}
