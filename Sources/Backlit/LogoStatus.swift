import Foundation

/// Keep small, nonzero requests distinct from Off. Whole values follow the
/// existing round-to-nearest convention, including half-percentage ties.
enum LogoPercentage {
    static func format(_ level: Double, locale: Locale, includeSign: Bool = false) -> String {
        let value = Effects.clamp(level)
        let tiny = value > 0 && value < 0.0001
        let prefix = tiny ? "<" : ""
        let fraction = value < 0.01 ? (tiny ? 0.0001 : value) : Double(Effects.percent(value)) / 100
        if includeSign {
            return prefix + fraction.formatted(.percent.precision(.fractionLength(0...2)).locale(locale))
        }
        return prefix + (fraction * 100).formatted(.number.precision(.fractionLength(0...2)).locale(locale))
    }
}

/// Reports hardware-disabled separately from the requested effect level.
/// A confirmed mapping/enable flag does not measure emitted light or nits.
struct LogoStatus: Equatable {
    let level: Double
    let detail: String
    let statusLabel: String?
    let isUnavailable: Bool

    init(requested: Double, hardwareEnabled: Bool?, controlling: Bool, lidClosed: Bool, preview: Bool, paused: Bool = false,
         locale: Locale = .autoupdatingCurrent) {
        func percent(_ value: Double) -> String {
            if value > 0 && value < 0.01 { return LogoPercentage.format(value, locale: locale) }
            return String(Effects.percent(value))
        }
        isUnavailable = !preview && hardwareEnabled != false && (!controlling || hardwareEnabled == nil)
        if preview {
            statusLabel = "Preview only"
            level = Effects.clamp(requested)
            detail = "Preview · \(percent(level))% requested"
        } else if paused {
            // A retired session confirms neither the requested output nor Off.
            statusLabel = "Light output paused"
            detail = "Light output paused"
            level = 0
        } else if hardwareEnabled == false {
            statusLabel = lidClosed ? "Off · lid closed" : "Off"
            level = 0
            detail = lidClosed ? "Logo off · lid closed" : "Logo off · hardware disabled"
        } else if !controlling {
            statusLabel = "State unavailable"
            level = 0
            detail = "Logo state unavailable · not controlling hardware"
        } else if hardwareEnabled == nil {
            statusLabel = "State unavailable"
            level = 0
            detail = "Logo state unavailable · \(percent(requested))% requested"
        } else {
            statusLabel = nil
            level = Effects.clamp(requested)
            detail = "\(percent(level))% requested · hardware enabled"
        }
    }
}

/// A pre-apply sample can describe the sleeping/native light, not the
/// resumed effect. Take one extra read after the first confirmed apply.
struct LogoIndicatorObservation {
    private(set) var enabled: Bool?
    private var sampledAt: Double?
    private var needsPostApplySample = true
    private var wakeRefreshPending = false

    var confirmedEnabled: Bool? { needsPostApplySample ? nil : enabled }

    mutating func requirePostApplySample() {
        needsPostApplySample = true
    }

    mutating func invalidate() {
        enabled = nil
        sampledAt = nil
        needsPostApplySample = true
    }

    mutating func lifecycleTransition(resuming: Bool) {
        invalidate()
        wakeRefreshPending = resuming
    }

    mutating func observedLidOrLockTransition(resuming: Bool) {
        invalidate()
        // Polling may observe a close or lock during a queued system wake.
        // Only a new explicit interruption cancels that pending refresh.
        wakeRefreshPending = wakeRefreshPending || resuming
    }

    /// nil: don't publish yet; false: publish if the snapshot changed;
    /// true: force a reload even if the values match the last snapshot.
    mutating func takeRefresh(canPresent: Bool, observationChanged: Bool) -> Bool? {
        guard canPresent && (wakeRefreshPending || observationChanged) else { return nil }
        let forceReload = wakeRefreshPending
        wakeRefreshPending = false
        return forceReload
    }

    @discardableResult
    mutating func sample(at uptime: Double = ProcessInfo.processInfo.systemUptime, _ read: () -> Bool?) -> Bool {
        let previous = enabled
        enabled = read()
        sampledAt = enabled == nil || !uptime.isFinite ? nil : uptime
        return previous != enabled
    }

    func sampleAge(at uptime: Double) -> Double? {
        guard let sampledAt, uptime.isFinite, uptime >= sampledAt else { return nil }
        let age = uptime - sampledAt
        return age.isFinite ? age : nil
    }

    /// Returns true when a post-apply observation was taken, even if the flag
    /// didn't change: a newly applied effect can also change the tile state.
    mutating func sampleAfterApply(awake: Bool, applied: Bool, read: () -> Bool?) -> Bool {
        guard awake, applied, needsPostApplySample else { return false }
        needsPostApplySample = false
        sample(read)
        return true
    }
}
