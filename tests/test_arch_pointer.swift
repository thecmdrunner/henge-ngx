import CoreGraphics

@main
struct ArchPointerTests {
    static func touches() {
        typealias Contact = ArchTouch<String>.Contact
        func expect(_ got: [Contact], _ want: [Contact], _ what: String) {
            precondition(got == want, "\(what): \(got)")
        }
        let p = CGPoint(x: 0.25, y: 0.5), r = CGPoint(x: 0.75, y: 1)
        var touch = ArchTouch<String>()
        expect(touch.began([("a", p), ("b", r)]),
               [Contact(slot: 0, phase: .down, position: p), Contact(slot: 1, phase: .down, position: r)], "two land")
        expect(touch.moved([("b", p), ("stranger", p)]), [Contact(slot: 1, phase: .move, position: p)], "one moves")
        expect(touch.ended(["a"]), [Contact(slot: 0, phase: .up)], "one lifts")
        expect(touch.moved([("a", r), ("b", r)]), [Contact(slot: 1, phase: .move, position: r)], "a slot stays with its finger")
        expect(touch.began([("c", r)]), [Contact(slot: 0, phase: .down, position: r)], "the next finger takes the free slot")
        expect(touch.ended(["b"]), [Contact(slot: 1, phase: .up)], "iPadOS takes one")
        expect(touch.ended(["c"]), [Contact(slot: 0, phase: .up)], "last lifts")
        precondition(touch.isEmpty)

        // Four fingers belong to Henge, however they land and until all lift.
        _ = touch.began([("a", p), ("b", p)])
        _ = touch.began([("c", p)])
        expect(touch.began([("d", p)]), [Contact(slot: 0, phase: .up), Contact(slot: 1, phase: .up),
                                         Contact(slot: 2, phase: .up)], "a fourth finger lifts them")
        expect(touch.moved([("a", r), ("d", r)]), [], "nothing moves after that")
        expect(touch.ended(["a", "b", "d"]), [], "nor lifts twice")
        expect(touch.began([("e", p)]), [], "nor starts with one finger left")
        expect(touch.ended(["c", "e"]), [], "until the screen is empty")
        expect(touch.began([("f", p)]), [Contact(slot: 0, phase: .down, position: p)], "then touches again")
        expect(touch.endAll(), [Contact(slot: 0, phase: .up)], "leaving the screen lifts")
        expect(touch.began([("a", p), ("b", p), ("c", p), ("d", p)]), [], "four at once never reach Linux")
        expect(touch.ended(["a", "b", "c", "d"]), [], "and have nothing to lift")

        // No screen to touch yet, for one that landed too early.
        expect(touch.began([("early", nil)]), [], "no position")
        expect(touch.moved([("early", p)]), [], "cannot start by moving")
        expect(touch.ended(["early"]), [], "or lift")

        // Each finger goes where it is: rotated, in a window and on the fitted boot console.
        for (view, metal, at, want) in [
            (CGRect(x: 0, y: 0, width: 1032, height: 1376), true, CGPoint(x: 258, y: 1376), CGPoint(x: 0.25, y: 1)),
            (CGRect(x: 0, y: 0, width: 733, height: 975), true, CGPoint(x: 733, y: 487.5), CGPoint(x: 1, y: 0.5)),
            (CGRect(x: 0, y: 0, width: 1600, height: 864), false, CGPoint(x: 480, y: 216), CGPoint(x: 0.25, y: 0.25)),
            (CGRect(x: 0, y: 0, width: 1600, height: 864), false, CGPoint(x: 100, y: 216), CGPoint(x: 0, y: 0.25))
        ] {
            var one = ArchTouch<String>()
            expect(one.began([("a", ArchPointer.position(at, in: view, metal: metal))]),
                   [Contact(slot: 0, phase: .down, position: want)], "finger at \(at) in \(view)")
        }
    }

    static func main() {
        for pad in [false, true] {
            for locked in [false, true] {
                precondition(ArchPointer.mode(active: false, isPad: pad, locked: locked) == .inactive)
                let active = ArchPointer.mode(active: true, isPad: pad, locked: locked)
                precondition(active == (pad && !locked ? .absolute : .relative))
            }
        }

        func check(_ view: CGRect, _ metal: Bool, _ x: CGFloat, _ y: CGFloat, _ u: CGFloat, _ v: CGFloat) {
            let point = ArchPointer.position(CGPoint(x: x, y: y), in: view, metal: metal)
            guard let point, abs(point.x - u) < 1e-8, abs(point.y - v) < 1e-8 else {
                fatalError("Expected (\(u), \(v)) at (\(x), \(y)) in \(view), got \(String(describing: point))")
            }
        }

        // Full screen, portrait, a narrower window, and a raised keyboard.
        for (width, height) in [(1376, 1032), (1032, 1376), (1210, 834), (733, 975), (1408, 970), (1376, 508)] {
            let view = CGRect(x: 0, y: 0, width: width, height: height)
            check(view, true, 0, 0, 0, 0)
            check(view, true, view.width, view.height, 1, 1)
            check(view, true, view.width * 0.125, view.height * 0.875, 0.125, 0.875)
            check(view, true, -12, view.maxY + 9, 0, 1)
            check(view, true, view.maxX + 9, -12, 1, 0)
        }
        // Console and software output are centered and aspect fitted.
        let tall = CGRect(x: 40, y: 30, width: 640, height: 800)
        check(tall, false, 360, 430, 0.5, 0.5)
        check(tall, false, 200, 214, 0.25, 0)
        check(tall, false, 520, 646, 0.75, 1)
        check(tall, false, 360, 820, 0.5, 1)
        let wide = CGRect(x: 10, y: 15, width: 1600, height: 864)
        check(wide, false, 100, 447, 0, 0.5)
        check(wide, false, 490, 663, 0.25, 0.75)
        check(wide, false, 1540, 447, 1, 0.5)
        precondition(ArchPointer.position(.zero, in: .zero, metal: true) == nil)
        precondition(ArchPointer.position(.zero, in: .null, metal: false) == nil)
        precondition(ArchPointer.position(CGPoint(x: CGFloat.nan, y: 1), in: wide, metal: true) == nil)
        precondition(ArchPointer.position(CGPoint(x: 2, y: CGFloat.infinity), in: tall, metal: false) == nil)

        var motion = PhysicalMouseMotion()
        precondition(motion.move(0.2, 0.3, speed: 1) == nil)
        for bad in [Float.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -32768] {
            precondition(motion.move(bad, 4, speed: 1) == nil)
            precondition(motion.move(4, bad, speed: 1) == nil)
        }
        let carry = motion.move(0.35, 0.25, speed: 1)
        precondition(carry?.0 == 1 && carry?.1 == -1)
        motion = PhysicalMouseMotion()
        let step = motion.move(-5, 2, speed: 2)
        precondition(step?.0 == -10 && step?.1 == -4)
        touches()
        print("PASS: Omarchy pointer lock, screen mapping, touches, edge drags and raw motion")
    }
}
