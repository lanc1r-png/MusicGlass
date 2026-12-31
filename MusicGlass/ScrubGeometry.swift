import Foundation

/// Pure, shared math for the player’s touch and accessibility controls.
enum ScrubGeometry {
    static func unit(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }

    static func fraction(at location: Double, width: Double) -> Double? {
        guard location.isFinite, width.isFinite, width > 0 else { return nil }
        return unit(location / width)
    }

    static func adjustedPosition(_ current: Double, duration: Double, step: Double) -> Double? {
        guard current.isFinite, duration.isFinite, duration > 0, step.isFinite else { return nil }
        let proposed = current + step
        guard proposed.isFinite else { return nil }
        return min(max(proposed, 0), duration)
    }
}
