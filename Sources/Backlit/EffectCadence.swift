import Foundation

/// Slow effects retain continuous native interpolation with fewer feedback
/// samples. Music and interactive responses keep their existing 20 Hz cadence.
enum EffectCadence {
    static func animationInterval(for mode: GlowMode, output: Double = 0) -> Double {
        // The slowest native rise still travels about half a percentage
        // point in 100 ms. Check dim activity frames sooner to limit overshoot.
        if mode == .activity, output > 0, output < 0.03 { return 0.05 }
        switch mode {
        case .steady, .breathe, .battery, .activity: return 0.1
        default: return 0.05
        }
    }
}
