import SwiftUI
import UIKit

/// Fingers touch Linux's screen where they are, or act as a relative
/// trackpad. An unlocked physical pointer maps to the desktop here. A
/// locked one uses GameController in HardwareMouse.
struct ArchTrackpad: UIViewRepresentable {
    let metal: Bool
    let retina: Bool
    let touchScreen: Bool
    let reveal: () -> Void
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ uiView: Surface, context: Context) {
        uiView.metal = metal
        uiView.retina = retina
        uiView.touchScreen = touchScreen
        uiView.reveal = reveal
    }

    final class Surface: UIView, UIPointerInteractionDelegate, UIGestureRecognizerDelegate {
        var metal = false
        var retina = false
        var reveal: (() -> Void)?
        var touchScreen = false {
            didSet {
                guard touchScreen != oldValue else { return }
                send(fingers.endAll())
                for recognizer in trackpad { recognizer.isEnabled = !touchScreen }
            }
        }
        private var fingers = ArchTouch<ObjectIdentifier>()
        private var trackpad: [UIGestureRecognizer] = []
        private var last = CGPoint.zero
        private var fraction = CGPoint.zero
        private var dragging = false

        init() {
            super.init(frame: .zero)
            isMultipleTouchEnabled = true
            addInteraction(UIPointerInteraction(delegate: self))
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered))
            hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
            addGestureRecognizer(hover)
            let wheel = UIPanGestureRecognizer(target: self, action: #selector(scrolled))
            wheel.delegate = self
            wheel.allowedScrollTypesMask = .all
            wheel.allowedTouchTypes = []
            addGestureRecognizer(wheel)
            let controls = UITapGestureRecognizer(target: self, action: #selector(showControls))
            controls.numberOfTouchesRequired = 4
            // A waiting recognizer would hold back every finger's lift.
            controls.delaysTouchesEnded = false
            let tap = UITapGestureRecognizer(target: self, action: #selector(click))
            let secondary = UITapGestureRecognizer(target: self, action: #selector(click))
            secondary.numberOfTouchesRequired = 2
            let pan = UIPanGestureRecognizer(target: self, action: #selector(movePointer))
            pan.maximumNumberOfTouches = 1
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrollPointer))
            scroll.minimumNumberOfTouches = 2
            scroll.maximumNumberOfTouches = 2
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(drag))
            hold.minimumPressDuration = 0.35
            trackpad = [tap, secondary, pan, scroll, hold]
            for recognizer in [controls] + trackpad {
                recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                                NSNumber(value: UITouch.TouchType.pencil.rawValue)]
                addGestureRecognizer(recognizer)
            }
        }

        required init?(coder: NSCoder) { fatalError("Created programmatically") }

        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
            .hidden()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                releaseDrag()
                send(fingers.endAll())
                HardwareMouse.shared.archButtonMask([])
            }
        }

        private func send(_ contacts: [ArchTouch<ObjectIdentifier>.Contact]) {
            guard !contacts.isEmpty else { return }
            let report = contacts.map {
                henge_touch(slot: $0.slot, phase: $0.phase.rawValue, x: $0.position.x, y: $0.position.y)
            }
            henge_vm_touchscreen(report, Int32(report.count))
        }

        /// The fingers and Apple Pencil among the touches, empty when they act as a trackpad.
        private func screen(_ touches: Set<UITouch>) -> [(ObjectIdentifier, CGPoint?)] {
            guard touchScreen else { return [] }
            return touches.filter { $0.type == .direct || $0.type == .pencil }.map {
                (ObjectIdentifier($0), ArchPointer.position($0.location(in: self), in: bounds, metal: metal))
            }
        }

        private func point(at location: CGPoint) {
            guard HardwareMouse.shared.archPointer == .absolute,
                  let p = ArchPointer.position(location, in: bounds, metal: metal) else { return }
            henge_vm_pointer_at(p.x, p.y)
        }

        @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
            if gesture.state == .began || gesture.state == .changed {
                point(at: gesture.location(in: self))
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other is UIHoverGestureRecognizer
        }

        @objc private func scrolled(_ gesture: UIPanGestureRecognizer) {
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            guard delta != .zero, HardwareMouse.shared.archPointer == .absolute else { return }
            // UIKit can deliver the wheel before hover in the same event.
            // Let hover position the pointer first. The pan's location
            // tracks the scrolling content and can land in another pane.
            DispatchQueue.main.async { [weak self] in
                guard self?.window != nil else { return }
                HardwareMouse.shared.archScroll(delta)
            }
        }

        // UIKit calls these once per display frame with every finger that
        // changed, its samples since the last frame already merged. So
        // each call is one report.
        //
        // Hover pauses while a button is held. Always submit the exact
        // press and release positions on the same queue as the button.
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            send(fingers.began(screen(touches)))
            guard let pointer = touches.first(where: { $0.type == .indirectPointer }) else { return }
            point(at: pointer.location(in: self))
            let mask = event?.buttonMask ?? []
            HardwareMouse.shared.archButtonMask(mask.isEmpty ? .primary : mask)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            send(fingers.moved(screen(touches)))
            guard let pointer = touches.first(where: { $0.type == .indirectPointer }) else { return }
            point(at: pointer.location(in: self))
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            let lifted = screen(touches)
            send(fingers.ended(lifted.map(\.0)))
            if !lifted.isEmpty && fingers.isEmpty { StickyKeys.shared.releaseAll() }
            guard let pointer = touches.first(where: { $0.type == .indirectPointer }) else { return }
            point(at: pointer.location(in: self))
            HardwareMouse.shared.archButtonMask([])
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            send(fingers.ended(screen(touches).map(\.0)))
            if touches.contains(where: { $0.type == .indirectPointer }) {
                HardwareMouse.shared.archButtonMask([])
            }
        }

        @objc private func showControls() { reveal?() }

        @objc private func click(_ g: UITapGestureRecognizer) {
            let button: Int32 = g.numberOfTouchesRequired == 2 ? 1 : 0
            henge_vm_mouse_button(button, 1)
            henge_vm_mouse_button(button, 0)
            StickyKeys.shared.releaseAll()
        }

        private func motion(_ delta: CGPoint) {
            // libinput moves in logical pixels, even on a 2x output.
            guard let screen = window?.windowScene?.screen,
                  let layout = ArchDisplayLayout(view: bounds.size, screen: screen.bounds.size,
                                                 native: screen.nativeBounds.size,
                                                 retina: metal && retina, isPad: Device.isPad) else { return }
            let scale = min(max(CGFloat(layout.width) / bounds.width, 1.15), 2.4)
            fraction.x += delta.x * scale
            fraction.y += delta.y * scale
            let dx = Int32(fraction.x), dy = Int32(fraction.y)
            fraction.x -= CGFloat(dx)
            fraction.y -= CGFloat(dy)
            if dx != 0 || dy != 0 { henge_vm_mouse_move(dx, dy) }
        }

        @objc private func movePointer(_ g: UIPanGestureRecognizer) {
            motion(g.translation(in: self))
            g.setTranslation(.zero, in: self)
        }

        @objc private func scrollPointer(_ g: UIPanGestureRecognizer) {
            let delta = g.translation(in: self)
            let dx = Int32(delta.x / 24), dy = Int32(delta.y / 24)
            if dx != 0 || dy != 0 {
                henge_vm_mouse_scroll(-dx, dy)
                g.setTranslation(CGPoint(x: delta.x - CGFloat(dx) * 24, y: delta.y - CGFloat(dy) * 24), in: self)
            }
        }

        @objc private func drag(_ g: UILongPressGestureRecognizer) {
            let location = g.location(in: self)
            switch g.state {
            case .began:
                dragging = true
                last = location
                henge_vm_mouse_button(0, 1)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            case .changed:
                motion(CGPoint(x: location.x - last.x, y: location.y - last.y))
                last = location
            default:
                releaseDrag()
            }
        }

        private func releaseDrag() {
            if dragging { henge_vm_mouse_button(0, 0) }
            dragging = false
        }
    }
}
