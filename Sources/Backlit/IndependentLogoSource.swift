import Foundation

/// A logo-only nits curve, never a display brightness setting. Keep the source
/// bounded to the requested source level even if a native refresh resets the fade.
struct LogoSourceRecovery: Codable, Equatable {
    let original: [[Double]]
    let previous: [[Double]]
    let requested: [[Double]]
    static func curve(_ level: Double) -> [[Double]] {
        let nits = Effects.clamp(level) * 1000
        return [[0, nits], [Double(Float.greatestFiniteMagnitude), nits]]
    }
    static func isBoundedCurve(_ rows: [[Double]]) -> Bool {
        rows.count == 2 && rows.allSatisfy { $0.count == 2 } &&
        rows[0][0] == 0 && rows[1][0] == Double(Float.greatestFiniteMagnitude) &&
        rows[0][1].isFinite && (0...1000).contains(rows[0][1]) && rows[0][1] == rows[1][1]
    }
    var valid: Bool {
        LogoDevice.valid(original) && (LogoDevice.equivalent(previous, original) || Self.isBoundedCurve(previous)) && Self.isBoundedCurve(requested)
    }
    func owns(_ current: [[Double]]?) -> Bool {
        guard let current, valid else { return false }
        return [original, previous, requested].contains { LogoDevice.equivalent(current, $0) }
    }
}

final class IndependentLogoSource {
    private let original: [[Double]]
    private var expected: [[Double]]
    private(set) var installed = false
    private var pendingStableChange: (nits: Double, deadline: Double)?
    var waitingForStableChange: Bool { pendingStableChange != nil }
    var recovery: LogoSourceRecovery { .init(original: original, previous: expected, requested: LogoSourceRecovery.curve(0)) }
    init(original: [[Double]]) { self.original = original; expected = original }
    func validate(_ current: [[Double]]?) throws {
        guard let current, LogoDevice.valid(original), LogoDevice.equivalent(current, expected) else {
            throw RuntimeServices.failure("The logo brightness source changed. Recovery was retained.")
        }
    }
    func plan(_ level: Double, current: [[Double]]?) throws -> LogoSourceRecovery? {
        guard level.isFinite else { throw RuntimeServices.failure("Invalid logo brightness.") }
        try validate(current)
        let next = LogoSourceRecovery.curve(level)
        guard !installed || !LogoDevice.equivalent(expected, next) else { return nil }
        return .init(original: original, previous: expected, requested: next)
    }
    /// Coalesce slider edits to a stable source before a native refresh. Startup,
    /// Off, and the first rise from zero keep their existing immediate path.
    func shouldWaitForStableChange(_ plan: LogoSourceRecovery?, enabled: Bool, now: () -> Double) throws -> Bool {
        guard enabled, installed, let plan, (plan.previous.first?[1] ?? 0) > 0, plan.requested[0][1] > 0 else {
            pendingStableChange = nil
            return false
        }
        let time = now()
        guard time.isFinite, time >= 0 else { throw RuntimeServices.failure("The logo output deadline is unavailable.") }
        let nits = plan.requested[0][1]
        if let pendingStableChange, pendingStableChange.nits == nits {
            return time < pendingStableChange.deadline
        }
        pendingStableChange = (nits, time + 0.12)
        return true
    }
    private var retryAt: Double?
    private var retried = false
    // CPU and Network may install a temporary dark curve while measuring.
    // Remember the last *observed* owned baseline across that zero curve,
    // but never retain evidence across an explicit Off.
    private var confirmedNits: Double?

    func discardBaseline() {
        confirmedNits = nil
        retryAt = nil
    }

    // Once the observed baseline moves, a later dip may be an ambient
    // limit. A fractional fade must not re-arm a retry on that dip.
    func observeBaseline(_ nits: Double?) {
        guard installed, let nits else { return }
        func matches(_ value: Double) -> Bool {
            abs(nits - value) <= max(0.001, value * 0.000001)
        }
        let current = expected[0][1]
        if current > 0 && matches(current) {
            confirmedNits = current
        } else if let previous = confirmedNits, !matches(previous) {
            confirmedNits = nil
        }
    }

    /// A just-installed curve can take more than a second to settle. Permit
    /// one more guarded refresh per installed curve, without rewriting it.
    func shouldRetryRefresh(shortfall: Bool, activeSourceNits: Double?, now: () -> Double) throws -> Bool {
        observeBaseline(activeSourceNits)
        let stillOnPreviousCurve = activeSourceNits != nil &&
            confirmedNits.map { $0 < expected[0][1] * 0.99 } == true
        guard shortfall || stillOnPreviousCurve, installed, !retried else { retryAt = nil; return false }
        let time = now()
        guard time.isFinite, time >= 0 else { throw RuntimeServices.failure("The logo output deadline is unavailable.") }
        guard let retryAt else { self.retryAt = time + 1.5; return false }
        guard time >= retryAt else { return false }
        retried = true
        self.retryAt = nil
        return true
    }
    func didInstall(_ plan: LogoSourceRecovery) {
        retryAt = nil
        retried = false
        expected = plan.requested
        installed = true
        pendingStableChange = nil
    }
}
