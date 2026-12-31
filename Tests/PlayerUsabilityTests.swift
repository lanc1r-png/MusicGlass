import Foundation

@main
struct PlayerUsabilityTests {
    static func main() {
        precondition(ScrubGeometry.fraction(at: 0, width: 200) == 0)
        precondition(ScrubGeometry.fraction(at: 50, width: 200) == 0.25)
        precondition(ScrubGeometry.fraction(at: 180, width: 200) == 0.9)
        precondition(ScrubGeometry.fraction(at: -5, width: 200) == 0)
        precondition(ScrubGeometry.fraction(at: 205, width: 200) == 1)
        precondition(ScrubGeometry.fraction(at: 10, width: 0) == nil)
        precondition(ScrubGeometry.fraction(at: .nan, width: 200) == nil)
        precondition(ScrubGeometry.fraction(at: 10, width: .infinity) == nil)
        precondition(ScrubGeometry.adjustedPosition(30, duration: 90, step: 10) == 40)
        precondition(ScrubGeometry.adjustedPosition(2, duration: 90, step: -10) == 0)
        precondition(ScrubGeometry.adjustedPosition(88, duration: 90, step: 10) == 90)
        precondition(ScrubGeometry.adjustedPosition(0, duration: 0, step: 10) == nil)
        precondition(ScrubGeometry.adjustedPosition(.nan, duration: 90, step: 10) == nil)
        precondition(ScrubGeometry.unit(-0.2) == 0)
        precondition(ScrubGeometry.unit(1.2) == 1)
        precondition(ScrubGeometry.unit(.infinity) == nil)
        print("Player usability geometry: passed")
    }
}
