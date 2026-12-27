import UIKit

/// An invisible scroll view that nothing is drawn in. iPadOS moves it exactly as it would any app's content, with the
/// momentum, wheel smoothing and direction the iPad is set to, and Linux gets the distance it moved.
final class ScrollPhysics: UIScrollView, UIScrollViewDelegate {
    /// Distances in points, positive further down and right.
    var moved: (CGPoint) -> Void = { _ in }
    var rested: () -> Void = {}
    var began: () -> Void = {}
    private static let live = NSHashTable<ScrollPhysics>.weakObjects()
    private var last = CGPoint.zero
    private static let middle = CGPoint(x: 1_000_000, y: 1_000_000)

    /// The recognizer goes on `surface`, so this view never stands between a finger and Linux.
    init(on surface: UIView, touches: [NSNumber], fingers: Int) {
        super.init(frame: surface.bounds)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        isHidden = true
        delegate = self
        bounces = false
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        scrollsToTop = false
        isDirectionalLockEnabled = true
        contentInsetAdjustmentBehavior = .never
        contentSize = CGSize(width: 2 * Self.middle.x, height: 2 * Self.middle.y)
        surface.addSubview(self)
        surface.addGestureRecognizer(panGestureRecognizer)
        panGestureRecognizer.allowedTouchTypes = touches
        panGestureRecognizer.allowedScrollTypesMask = touches.isEmpty ? .all : []
        panGestureRecognizer.minimumNumberOfTouches = fingers
        panGestureRecognizer.maximumNumberOfTouches = fingers
        recenter()
        Self.live.add(self)
    }

    required init?(coder: NSCoder) { fatalError("Created programmatically") }

    private func recenter() {
        last = Self.middle
        contentOffset = Self.middle
    }

    /// A click or key ends the momentum, as it would on the iPad.
    static func haltAll() { for physics in live.allObjects { physics.halt() } }

    func halt() {
        guard isDecelerating else { return }
        setContentOffset(contentOffset, animated: false)
        rest()
    }

    private func rest() {
        rested()
        recenter()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let delta = CGPoint(x: contentOffset.x - last.x, y: contentOffset.y - last.y)
        last = contentOffset
        if delta != .zero { moved(delta) }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { began() }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        // Control and scroll zooms in most programs. Momentum would run past the size wanted.
        if !panGestureRecognizer.modifierFlags.isDisjoint(with: [.control, .command]) {
            targetContentOffset.pointee = contentOffset
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { rest() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { rest() }
}
