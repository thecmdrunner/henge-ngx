import CoreGraphics

/// The fingers Linux has on its touchscreen. UIKit names a finger by its
/// UITouch, evdev by a slot, so each keeps the lowest free slot from the
/// moment it lands until it lifts.
struct ArchTouch<Finger: Hashable> {
    enum Phase: Int32 { case down, move, up }

    struct Contact: Equatable {
        let slot: Int32
        let phase: Phase
        var position = CGPoint.zero
    }

    /// Four fingers show Henge's controls. Linux gets up to three.
    static var limit: Int { 3 }

    private var landed: Set<Finger> = []
    private var slots: [Finger: Int32] = [:]
    /// The gesture has gone to Henge: Linux sees no more of it, even after a finger lifts.
    private var taken = false

    var isEmpty: Bool { landed.isEmpty }

    /// Positions run from 0 to 1 across the Linux screen, nil without one.
    mutating func began(_ fingers: [(Finger, CGPoint?)]) -> [Contact] {
        landed.formUnion(fingers.map(\.0))
        if landed.count > Self.limit { taken = true }
        guard !taken else { return lift(Array(slots.keys)) }
        return fingers.compactMap { finger, position in
            guard let position, slots[finger] == nil,
                  let slot = (0..<Int32(Self.limit)).first(where: { !slots.values.contains($0) }) else { return nil }
            slots[finger] = slot
            return Contact(slot: slot, phase: .down, position: position)
        }
    }

    func moved(_ fingers: [(Finger, CGPoint?)]) -> [Contact] {
        fingers.compactMap { finger, position in
            guard let position, let slot = slots[finger] else { return nil }
            return Contact(slot: slot, phase: .move, position: position)
        }
    }

    /// Lifted, or cancelled by iPadOS.
    mutating func ended(_ fingers: [Finger]) -> [Contact] {
        landed.subtract(fingers)
        if landed.isEmpty { taken = false }
        return lift(fingers)
    }

    mutating func endAll() -> [Contact] { ended(Array(landed)) }

    private mutating func lift(_ fingers: [Finger]) -> [Contact] {
        fingers.compactMap { slots.removeValue(forKey: $0) }.sorted().map { Contact(slot: $0, phase: .up) }
    }
}
