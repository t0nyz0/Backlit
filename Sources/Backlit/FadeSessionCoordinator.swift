import Foundation
import OSLog

enum FadeApplyResult: Equatable { case applied, waiting, paused }

/// Only known lifecycle/output interruptions qualify for automatic retirement.
/// Ownership, journal integrity and generic hardware failures remain errors.
enum FadeSessionInterruption: LocalizedError {
    enum TimeoutCause { case unconfirmed, sourceUnavailable }
    case lifecycle, outputTimeout(String, cause: TimeoutCause = .unconfirmed)
    /// The lid opened or closed, so the session must be replaced by one of the
    /// other kind. This is expected behavior, not a fault.
    case sourceMode
    var errorDescription: String? {
        switch self {
        case .lifecycle: return "Logo control is recovering after a system transition."
        case .sourceMode: return "Logo control is switching between open-lid and closed-lid lighting."
        case .outputTimeout(let message, _): return message
        }
    }
}

/// Native sleep can precede the main-queue workspace callback. Leave retirement
/// with the model's bounded lifecycle cleanup instead of treating it as a failed frame.
struct NativeDisplayPause: Error {}

/// A read-only probe may outlive the retired session. It cannot write,
/// renew a timer or grant permission to animate.
struct ClosedSourceProbe {
    let available: () throws -> Bool
}

protocol FadeEffectSession: AnyObject {
    func verifiedSourceGate() throws -> ClosedSourceProbe?
    var verifiedDisplayPause: Bool { get }
    var needsAnimation: Bool { get }
    var ownsIndependentSource: Bool { get }
    var recoveryToken: UUID? { get }
    func apply(_ brightness: Double, closedLidRequested: Bool, frameInterval: Double, stableSourceLevel: Double?) throws -> FadeApplyResult
    func restore() throws
}

extension FadeEffectSession {
    func verifiedSourceGate() throws -> ClosedSourceProbe? { nil }
    var verifiedDisplayPause: Bool { false }
    var ownsIndependentSource: Bool { false }
    var recoveryToken: UUID? { nil }
}

/// Owns only the animation session, not the logo lease or saved native mapping.
/// A normal lid-policy pause must verify cleanup before forgetting the session.
final class FadeSessionCoordinator {
    private let recoveryLogger = Logger(subsystem: "local.backlit", category: "recovery")
    private let physicalLid: () -> Bool?
    private let makeSession: (Bool) throws -> any FadeEffectSession
    private let durableRecovery: AutomaticFadeRecovery?
    private var pendingDurableCleanup: (token: UUID, reason: AutomaticRecoveryStore.Reason)?
    private var session: (any FadeEffectSession)?
    private var recoveryRequired = false
    private var terminalObservationFailed = false
    private let now: () -> Double
    private var retries = 0
    private var retryAfter: Double?
    private var healthySince: Double?
    private var terminalFailure: Error?
    private var sourcePause: (intent: UUID, probe: ClosedSourceProbe, checkAfter: Double, positive: Bool)?
    private var sessionIntent: UUID?
    private(set) var automaticRecoveryPending = false
    /// A lid transition retires the session while the lid, display and
    /// keyboard are still settling, so its verified cleanup can fail for a
    /// moment. That cleanup is retried a bounded number of times before the
    /// failure is reported; the old session and its journal are kept meanwhile.
    static let swapRetirementLimit = 6
    private var swapPending = false
    private var swapAttempts = 0
    private var swapRetryAfter: Double?
    var needsAnimation: Bool { automaticRecoveryPending || retryAfter != nil || swapPending || session?.needsAnimation == true }
    var verifiedDisplayPause: Bool { session?.verifiedDisplayPause == true }
    var hasSession: Bool { session != nil }
    var recoveryToken: UUID? { session?.recoveryToken }
    var ownsIndependentSource: Bool { session?.ownsIndependentSource == true }
    init(physicalLid: @escaping () -> Bool?, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }, durableRecovery: AutomaticFadeRecovery? = nil, makeSession: @escaping (Bool) throws -> any FadeEffectSession) {
        self.physicalLid = physicalLid; self.now = now; self.durableRecovery = durableRecovery; self.makeSession = makeSession
    }
    func apply(_ brightness: Double, closedLidRequested: Bool, frameInterval: Double,
               stableSourceLevel: Double? = nil) throws -> FadeApplyResult {
        if let terminalFailure { throw terminalFailure }
        if let pending = pendingDurableCleanup, let durableRecovery {
            if !closedLidRequested, durableRecovery.intentWasWithdrawn {
                try retire(); pendingDurableCleanup = nil; automaticRecoveryPending = false
                return .paused
            }
            guard try durableRecovery.cleanupReady() else { return .waiting }
            try durableRecovery.begin(token: pending.token, reason: pending.reason)
            return try finishDurableCleanup(token: pending.token)
        }
        if swapPending { return try retireForSwap() }
        if recoveryRequired {try retire()}
        guard let lid = physicalLid() else { throw RuntimeServices.failure("Physical lid state is unavailable.") }
        if lid && !closedLidRequested { return try pauseForLid() }
        if !lid { sourcePause = nil }
        if let pause = sourcePause {
            guard brightness > 0, durableRecovery?.activeIntentID == pause.intent else {
                sourcePause?.positive = false
                return .paused
            }
            let time = try checkedTime()
            guard time >= pause.checkAfter else { return .paused }
            let ready = try pause.probe.available()
            guard ready, pause.positive, physicalLid() == true,
                  durableRecovery?.activeIntentID == pause.intent else {
                sourcePause = (pause.intent, pause.probe, time + 1, ready)
                return .paused
            }
            sourcePause = nil
        }
        if let deadline = retryAfter {
            let time = try checkedTime()
            if time < deadline { return .waiting }
            retryAfter = nil
        }
        if session == nil {
            if let durableRecovery, try !durableRecovery.admit(allowWithdrawnIntent: !closedLidRequested) { return .waiting }
            sessionIntent = closedLidRequested ? durableRecovery?.activeIntentID : nil
            session = try makeSession(closedLidRequested)
        }
        guard let session else { throw RuntimeServices.failure("Logo animation session is unavailable.") }
        let result: FadeApplyResult
        do {
            result = try session.apply(brightness, closedLidRequested: closedLidRequested, frameInterval: frameInterval,
                                       stableSourceLevel: stableSourceLevel)
        } catch {
            // A close can race the initial policy read or helper shutdown.
            // Only successful token-verified cleanup converts it into a pause.
            if !closedLidRequested, physicalLid() == true,
               error is FadeSessionInterruption || session.recoveryToken == nil {
                return try pauseForLid()
            }
            guard let interruption = error as? FadeSessionInterruption else { throw error }
            healthySince = nil
            if case .lifecycle = interruption, !closedLidRequested, session.verifiedDisplayPause {
                throw NativeDisplayPause()
            }
            if case .sourceMode = interruption {
                // Opening or closing the lid is not a failure. Retire the old
                // session with the usual verified cleanup and wait the same
                // one second as a first retry, but never spend the bounded
                // failure budget on it.
                return try retireForSwap()
            }
            if case .outputTimeout(_, .sourceUnavailable) = interruption,
               closedLidRequested, brightness > 0, !session.ownsIndependentSource,
               let intent = sessionIntent, durableRecovery?.activeIntentID == intent,
               session.recoveryToken != nil, physicalLid() == true,
               let probe = try session.verifiedSourceGate() {
                try retire()
                // Restore can pump Off or a lid change. Never replace a
                // session in the frame that released its ownership.
                automaticRecoveryPending = false
                retryAfter = nil
                if physicalLid() == true, durableRecovery?.activeIntentID == intent {
                    sourcePause = (intent, probe, try checkedTime() + 1, false)
                }
                return .paused
            }
            if closedLidRequested, let durableRecovery, let token = session.recoveryToken {
                let reason: AutomaticRecoveryStore.Reason
                switch interruption {
                case .lifecycle: reason = .lifecycle
                case .outputTimeout: reason = .outputTimeout
                case .sourceMode: preconditionFailure("Source swaps are handled above")
                }
                try durableRecovery.begin(token: token, reason: reason)
                recoveryLogger.notice("Recorded a bounded automatic recovery attempt before retiring the light session.")
                automaticRecoveryPending = true
                pendingDurableCleanup = (token, reason)
                return try finishDurableCleanup(token: token)
            }
            automaticRecoveryPending = true
            // Restoration must succeed before a replacement can be considered.
            // A failed restore retains the old session and its recovery gate.
            try retire()
            // Retirement may service run-loop callbacks for a lid close.
            // Re-sample after verified cleanup, before latching a failure.
            if !closedLidRequested, physicalLid() == true { return try pauseForLid() }
            guard retries < 3 else {
                terminalFailure = error
                recoveryLogger.error("Automatic fade recovery exhausted its retry budget; light control stopped.")
                throw error
            }
            let time = try checkedTime()
            retryAfter = time + pow(2, Double(retries))
            retries += 1
            recoveryLogger.notice("Verified fade retirement; scheduling recovery attempt \(self.retries).")
            return .waiting
        }
        if result == .applied {
            if let token = session.recoveryToken { try durableRecovery?.outputConfirmed(token: token) }
            if automaticRecoveryPending { recoveryLogger.notice("Automatic fade recovery confirmed a successful output frame.") }
            automaticRecoveryPending = false
            let time = now()
            if healthySince == nil { healthySince = time }
            if let start = healthySince, time.isFinite, time >= start, time - start >= 60 { retries = 0 }
        } else { healthySince = nil }
        if result == .paused {
            if !closedLidRequested, session.verifiedDisplayPause { throw NativeDisplayPause() }
            try retire()
        }
        return result
    }
    private func checkedTime() throws -> Double {
        let time = now()
        guard time.isFinite, time >= 0 else { throw RuntimeServices.failure("Logo recovery clock is unavailable.") }
        return time
    }

    private func pauseForLid() throws -> FadeApplyResult {
        try retire()
        sourcePause = nil
        retryAfter = nil
        automaticRecoveryPending = false
        return .paused
    }

    private func finishDurableCleanup(token: UUID) throws -> FadeApplyResult {
        // A known transient interruption permits bounded cleanup retries, not
        // replacement while an old owner or write may still be outstanding.
        do { try retire() }
        catch {
            recoveryLogger.notice("Transient light cleanup is still pending; retaining its durable retry budget.")
            return .waiting
        }
        try durableRecovery?.verified(token: token)
        pendingDurableCleanup = nil
        return .waiting
    }
    /// Manual restoration must clear a retired coordinator's failure latch,
    /// but only after any remaining durable recovery has been verified.
    func restore(recoverPending: () throws -> Void) throws {
        if !hasSession { try recoverPending() }
        try restore()
    }
    func restore() throws {
        try retire()
        sourcePause = nil
        retries = 0; retryAfter = nil; healthySince = nil; terminalFailure = nil; automaticRecoveryPending = false
        pendingDurableCleanup = nil
        swapPending = false; swapAttempts = 0; swapRetryAfter = nil
    }
    /// Retires the session for a lid transition. Returns `.waiting` both
    /// while a failed cleanup is waiting to be retried and after a verified
    /// retirement, until the replacement session may start. Nothing is
    /// replaced, and no effect runs, until the old cleanup is verified.
    private func retireForSwap() throws -> FadeApplyResult {
        let time = try checkedTime()
        if let deadline = swapRetryAfter, time < deadline { return .waiting }
        do { try retire() }
        catch {
            swapAttempts += 1
            guard swapAttempts < Self.swapRetirementLimit else {
                swapPending = false; swapAttempts = 0; swapRetryAfter = nil
                recoveryLogger.error("Lid-transition cleanup could not be verified after repeated attempts; light control stopped.")
                throw error
            }
            swapPending = true
            swapRetryAfter = time + min(4, 0.5 * pow(2, Double(swapAttempts - 1)))
            recoveryLogger.notice("Lid-transition cleanup not yet verified (attempt \(self.swapAttempts)); retrying shortly.")
            return .waiting
        }
        swapPending = false; swapAttempts = 0; swapRetryAfter = nil
        retryAfter = time + 1
        recoveryLogger.notice("Lid position changed; replacing the light session after verified retirement.")
        return .waiting
    }
    /// The watchdog has already performed restoration. Drop only the
    /// matching spent session after the owner has verified the receipt,
    /// original curve and outer journal under the cross-process lock.
    func finishVerifiedRetirement(token: UUID, verify: () throws -> Bool) rethrows -> Bool {
        guard session?.recoveryToken == token, ownsIndependentSource, recoveryRequired, terminalObservationFailed,
              terminalFailure == nil, pendingDurableCleanup == nil, !swapPending,
              retries < 3, try verify() else { return false }
        // An interrupted retirement exits apply before its normal retry
        // charge. A new token must not buy a new budget on each failure.
        retries += 1
        session = nil
        recoveryRequired = false
        terminalObservationFailed = false
        retryAfter = nil
        healthySince = nil
        automaticRecoveryPending = false
        return true
    }

    private func retire() throws {
        healthySince = nil
        guard let session else { return }
        recoveryRequired = true
        terminalObservationFailed = false
        do { try session.restore() }
        catch let failure as FadeTerminalObservationError {
            terminalObservationFailed = true
            throw failure
        }
        self.session = nil
        sessionIntent = nil
        recoveryRequired = false
    }
}
