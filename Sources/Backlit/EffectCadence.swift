import Foundation

/// Slow effects retain continuous native interpolation with fewer feedback
/// samples. Music and interactive responses keep their existing 20 Hz cadence.
enum EffectCadence {
    static let slowInterval = 0.1
    static func isDimActivity(_ output: Double) -> Bool { output > 0 && output < 0.03 }

    static func animationInterval(for mode: GlowMode, output: Double = 0) -> Double {
        // The slowest native rise still travels about half a percentage
        // point in 100 ms. Check dim activity frames sooner to limit overshoot.
        if mode == .activity, isDimActivity(output) { return 0.05 }
        switch mode {
        case .steady, .breathe, .battery, .activity: return slowInterval
        default: return 0.05
        }
    }
}

/// Network can spend seconds at a few thousandths of one percent. With a
/// full-scale source a single late correction can drive that fade to zero.
/// Shrink the source, keeping brightness = source × factor unchanged.
struct NetworkFade {
    private static let dimSource = 0.0125
    private(set) var ceiling = 1.0
    private(set) var planningInterval = EffectCadence.slowInterval
    private var previous: TimeInterval?
    private var intervals: [TimeInterval] = []

    mutating func update(output: Double, at now: TimeInterval) {
        let level = Effects.clamp(output)
        if level > 0 && level <= 0.005 {
            ceiling = Self.dimSource
        } else if level > ceiling {
            // A native refresh can reset the factor to full. Raise the
            // source only to the new peak. Retain it across smaller changes.
            ceiling = level
        }

        // Plan for recent delays without changing the timer or sampling rate.
        // Forget the window on idle, long pauses and clock discontinuities.
        let nominal = EffectCadence.animationInterval(for: .activity, output: level)
        planningInterval = nominal
        guard EffectCadence.isDimActivity(level), now.isFinite else {
            previous = nil
            intervals.removeAll(keepingCapacity: true)
            return
        }
        defer { previous = now }
        guard let previous, now > previous, now - previous < 1 else {
            intervals.removeAll(keepingCapacity: true)
            return
        }
        intervals.append(min(0.2, now - previous))
        // About 600 ms at normal cadence catches occasional stalls even
        // with ten on-time callbacks between them.
        if intervals.count > 12 { intervals.removeFirst() }
        planningInterval = max(nominal, intervals.max() ?? nominal)
    }
}
