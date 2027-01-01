import Foundation
import Darwin

/// Closed displays stop reevaluating the logo brightness mapping. Follow the
/// hardware fade factor instead, only within an owned closed-lid session.
final class ClosedLidEffect {
    typealias Sample = NativeLightSample.Sample
    struct Interface {
        var sample: () -> Sample?
        var sampleFailure: () -> NativeLightSample.Failure? = { nil }
        var duration: (Double) -> Bool
        var logicalState: (Int) -> Bool
        var keepKeyboardDark: () -> Bool
        var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
        var frameInterval: Double = 0.05
    }
    private let io: Interface
    private(set) var active = false
    private var direction: Int?
    private var moving = false
    private var holding = false
    private var zeroRiseStartedAt: Double?
    private var zeroBaselineStartedAt: Double?
    private struct EndpointRequest { let target: Double; let startedAt: Double }
    private var pendingEndpoint: EndpointRequest?
    private var confirmedHold: (ceiling: Double, time: Double)?
    var needsAnimation: Bool { zeroBaselineStartedAt != nil || (active && (moving || holding || pendingEndpoint != nil)) }
    func relinquish() { revision &+= 1; active = false; direction = nil; moving = false; holding = false; zeroRiseStartedAt = nil; zeroBaselineStartedAt = nil; pendingEndpoint = nil; confirmedHold = nil }
    init(interface: Interface) { io = interface }

    private var revision: UInt64 = 0
    struct Command { let duration: Double; let state: Int }
    struct Plan {
        fileprivate let owner: ObjectIdentifier
        fileprivate let revision: UInt64
        fileprivate let next: ClosedLidEffect
        let commands: [Command]
        // A successful plan may still be waiting for a native source, first
        // rise or exact endpoint. Command count alone cannot establish output.
        let result: FadeApplyResult
        let sourceBelowTarget: Bool
        let activeSourceNits: Double?
        var hasWrites: Bool { !commands.isEmpty }
    }
    /// Capture one sample/time and run the same controller against an inert
    /// recorder. No keyboard or hardware setter can run during planning.
    func plan(_ level: Double, frameInterval: Double = 0.05, openSourceLevel: Double? = nil) throws -> Plan {
        guard frameInterval.isFinite, (0.02...0.2).contains(frameInterval) else {throw RuntimeServices.failure("Invalid effect sampling interval.")}
        let sample=io.sample(), failure=io.sampleFailure(), now=io.now()
        var duration=0.0, commands:[Command]=[]
        let next=ClosedLidEffect(interface:.init(sample:{sample},sampleFailure:{failure},duration:{duration=$0;return true},logicalState:{commands.append(.init(duration:duration,state:$0));return true},keepKeyboardDark:{true},now:{now},frameInterval:frameInterval))
        copyState(to:next)
        // macOS can accept both curve and refresh while AppliedNits still
        // reflects the previous curve. Attenuate an over-bright source from
        // this frame's own sample. Never boost a low source or fight ambient
        // limits. Closed-lid sessions have no independently owned ceiling.
        var target = level
        var shortfall = false
        var activeSourceNits: Double?
        var settling = false
        next.confirmedHold = nil
        if let ceiling = openSourceLevel, ceiling > 0, level > 0,
           let sample, case let .baseline(nits, _) = sample.source {
            if sample.positiveSourceObserved { activeSourceNits = nits }
            let intended = ceiling * 1000
            if nits > intended * 1.01 {
                target = level * (intended / nits)
                if level == 1 {
                    // The native hold deliberately drifts toward dark between
                    // corrective writes. Keep a recently verified reading only
                    // through brief, small corrections at the same ceiling.
                    // Never extend its lifetime from another near miss.
                    let error = abs(sample.factor - target)
                    if sample.factor > 0, error <= min(0.012, target * 0.2) {
                        next.confirmedHold = (ceiling, now)
                    } else if let hold = confirmedHold, hold.ceiling == ceiling,
                              (0...0.35).contains(now - hold.time), error <= min(0.05, target * 0.2) {
                        next.confirmedHold = hold
                    } else {
                        settling = true
                    }
                }
            }
            shortfall = level == 1 && nits > 0 && nits < intended * 0.99
        }
        let frame = try next.apply(target)
        let result: FadeApplyResult = (shortfall || settling) && frame == .applied ? .waiting : frame
        return .init(owner:ObjectIdentifier(self),revision:revision,next:next,commands:commands,result:result,
                     sourceBelowTarget:shortfall, activeSourceNits:activeSourceNits)
    }
    func execute(_ plan: Plan) throws {
        guard plan.owner == ObjectIdentifier(self), plan.revision == revision else {
            throw RuntimeServices.failure("The planned logo frame is stale.")
        }
        revision &+= 1
        if plan.hasWrites {active=true}
        for command in plan.commands {try write(duration:command.duration,state:command.state)}
        plan.next.copyState(to:self)
    }
    private func copyState(to other: ClosedLidEffect) {
        other.active=active;other.direction=direction;other.moving=moving;other.holding=holding
        other.zeroRiseStartedAt=zeroRiseStartedAt;other.zeroBaselineStartedAt=zeroBaselineStartedAt
        other.pendingEndpoint=pendingEndpoint
        other.confirmedHold = confirmedHold
    }

    // Only a validated zero baseline or an explicitly absent native source
    // qualifies. FinalNits == 0 alone can be the result of our own fade.
    func sourceAvailable() throws -> Bool {
        let sample = io.sample()
        if sample == nil, Self.missingSource(io.sampleFailure()) { return false }
        guard let sample, NativeLightSample.validationFailure(sample) == nil else {
            throw RuntimeServices.failure("Closed-lid light output is unavailable.")
        }
        if case .baseline = sample.source { return sample.positiveSourceObserved }
        guard sample.positiveSourceObserved else {
            throw RuntimeServices.failure("Closed-lid light output is unavailable.")
        }
        return true
    }

    private static func missingSource(_ failure: NativeLightSample.Failure?) -> Bool {
        guard let failure, failure.reason == .missing else { return false }
        return failure.field == .appliedNits || failure.field == .multiplier
    }

    @discardableResult func apply(_ level: Double) throws -> FadeApplyResult {
        revision &+= 1
        guard level.isFinite else { throw RuntimeServices.failure("Closed-lid light output is unavailable.") }
        let observed = io.sample()
        if observed == nil, Self.missingSource(io.sampleFailure()) {
            // Clamshell permission does not prove native source availability.
            // Missing is not zero and is not readiness:
            // wait without writes, then use the bounded interruption recovery.
            return try waitForNativeSource(gated: level > 0)
        }
        guard let sample = observed, NativeLightSample.validationFailure(sample) == nil else {
            throw RuntimeServices.failure("Closed-lid light output is unavailable.")
        }
        let target = Effects.clamp(level)
        // Off must still select logical Blank while the native source is
        // gated, so a later source recovery cannot relight an Unblank state.
        let sourceAvailableForTarget = target == 0 || sample.positiveSourceObserved
        let gated: Bool
        if case .baseline = sample.source { gated = !sourceAvailableForTarget }
        else { gated = false }
        if pendingEndpoint?.target != target { pendingEndpoint = nil }
        // A delayed callback is not a failed fade if the endpoint is now
        // observed. Check its result before interpreting the elapsed deadline.
        if pendingEndpoint != nil, sample.factor == target, sourceAvailableForTarget {
            pendingEndpoint = nil; moving = false; holding = false
            zeroBaselineStartedAt = nil; zeroRiseStartedAt = nil
            return .applied
        }
        if let pending = pendingEndpoint {
            let now = io.now()
            guard now.isFinite, now >= pending.startedAt else {
                throw RuntimeServices.failure("The logo endpoint deadline is unavailable.")
            }
            guard now - pending.startedAt < 3 else {
                throw FadeSessionInterruption.outputTimeout("The requested logo endpoint was not confirmed. Logo control was stopped.",
                                                            cause: gated ? .sourceUnavailable : .unconfirmed)
            }
        }
        // Effects are normalized brightness, not an absolute photometric promise.
        // Retain macOS ambient limits; never divide by a low/zero baseline.
        // A temporarily gated output is valid: wait for the watchdog/hardware.
        guard sourceAvailableForTarget || sample.canAttemptFirstRise else {
            return try waitForNativeSource(gated: gated)
        }
        zeroBaselineStartedAt=nil
        let difference = target - sample.factor
        if sample.factor > 0 || target == 0 { zeroRiseStartedAt = nil; zeroBaselineStartedAt = nil }
        // Mark ownership before writes so a partial failure is restored too.
        active = true
        // A fixed 1.2-point tolerance lets a dim positive request coast
        // all the way to zero. Retarget while the native fade is still lit.
        let tolerance = min(0.012, target * 0.2)
        let nearInterior = target > 0 && target < 1 && sample.factor > 0 && abs(difference) <= tolerance
        if target == 0 || target == 1 {
            if pendingEndpoint != nil {
                // Wait for an exact observed endpoint after the command. Never
                // keep restarting an eased fade near zero/one: it can approach
                // the endpoint forever without actually reaching it.
                if sample.factor == target {
                    pendingEndpoint = nil; moving = false; holding = false
                    return .applied
                }
                return .waiting
            }
            let endpoint = target == 0 ? 1 : 2
            if sample.factor == target, direction == endpoint, !moving, !holding { return .applied }
            let now = io.now()
            guard now.isFinite, now >= 0 else {
                throw RuntimeServices.failure("The logo endpoint deadline is unavailable.")
            }
            // CoreBrightness may ignore a repeated logical state. Prime only
            // when that state is already selected or its direction is unknown.
            if direction == nil || direction == endpoint {
                try write(duration: 5, state: endpoint == 2 ? 1 : 2)
            }
            try write(duration: 0, state: endpoint)
            direction = endpoint; moving = true; holding = false
            zeroRiseStartedAt = nil
            pendingEndpoint = .init(target: target, startedAt: now)
            return .waiting
        }
        if nearInterior {
            if !holding {
                // Always settle toward dark with a finite residual lifetime.
                // Continue sampling so drift is corrected; never leave a
                // billion-second native ramp behind after a crash/sleep.
                if direction == 1 || direction == nil {try write(duration:5,state:2)}
                try write(duration:5,state:1)
                direction=1;moving=false;holding=true
            }
            return .applied
        }
        let next = difference > 0 ? 2 : 1
        if moving && direction == 2 && sample.factor == 0 && next == 2,
           let started = zeroRiseStartedAt {
            // A first rise waits for macOS's display-ready gate. Reissuing a
            // changing Breathe/Music target here can continually rearm it.
            let time = io.now()
            guard time.isFinite, time >= started else {
                throw RuntimeServices.failure("The logo output deadline is unavailable.")
            }
            guard time - started < 3 else {
                throw FadeSessionInterruption.outputTimeout("macOS has not enabled the closed-lid light output. Logo control was stopped.")
            }
            return .waiting
        }
        // Re-target a short eased step rather than let a full-range fade
        // overshoot a moving peak. A frame takes roughly 17 ms to begin;
        // budget the remaining frame interval for continuous native movement.
        if direction == nil || direction == next {
            try write(duration: 5, state: next == 2 ? 1 : 2)
        }
        let remaining = next == 2 ? 1 - sample.factor : sample.factor
        let fraction = min(0.98, abs(difference) / max(remaining, 0.0001))
        var lo = 0.0, hi = 1.0
        for _ in 0..<16 {
            let mid = (lo + hi) / 2
            let p = 1 - (1 + 6.51 * mid) * exp(-6.51 * mid)
            if p < fraction { lo = mid } else { hi = mid }
        }
        let calculated = max(0.04, min(5, max(0.005,io.frameInterval-0.015) / max(0.001, (lo + hi) / 2)))
        // The first hardware-ready frame can arrive between polls. Start that
        // rise gently so a low steady target does not briefly flash full scale.
        var duration = sample.factor == 0 && next == 2 ? max(0.5,calculated) : calculated
        // Only a delayed frame estimate exceeds the slowest normal timer.
        // Leave room for another correction on a steep positive-to-positive
        // descent. Both exact endpoints took their immediate path above.
        if next == 1, io.frameInterval > EffectCadence.slowInterval {
            duration = max(duration, 2 * io.frameInterval)
        }
        try write(duration: duration, state: next)
        direction = next; moving = true; holding = false
        if sample.factor == 0 && next == 2 {
            let time = io.now()
            guard time.isFinite, time >= 0 else { throw RuntimeServices.failure("The logo output deadline is unavailable.") }
            zeroRiseStartedAt = time
        }
        return sample.factor == 0 ? .waiting : .applied
    }
    private func waitForNativeSource(gated: Bool) throws -> FadeApplyResult {
        moving = false
        let time = io.now()
        guard time.isFinite, time >= 0, zeroBaselineStartedAt.map({ time >= $0 }) ?? true else {
            throw RuntimeServices.failure("The logo output deadline is unavailable.")
        }
        if zeroBaselineStartedAt == nil { zeroBaselineStartedAt = time }
        guard time - zeroBaselineStartedAt! < 3 else {
            throw FadeSessionInterruption.outputTimeout("The native logo brightness source is still unavailable. Logo control was stopped.",
                                                        cause: gated ? .sourceUnavailable : .unconfirmed)
        }
        return .waiting
    }
    private func write(duration: Double, state: Int) throws {
        let durationWritten = io.duration(duration)
        let stateWritten = durationWritten && io.logicalState(state)
        let keyboardSafe = io.keepKeyboardDark()
        guard durationWritten && stateWritten && keyboardSafe else {
            throw RuntimeServices.failure("Could not safely apply closed-lid lighting. Restore Light before retrying.")
        }
    }
    func restore() throws {
        revision &+= 1
        guard active else { zeroBaselineStartedAt = nil; return }
        try write(duration: 5, state: 1)
        try write(duration: 0, state: 2)
        active = false; direction = nil; moving = false; holding = false; zeroRiseStartedAt = nil; zeroBaselineStartedAt = nil; pendingEndpoint = nil; confirmedHold = nil
    }

    static func liveInterface(client existingClient: NSObject? = nil) -> Interface? {
        guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY | RTLD_LOCAL) != nil,
              let kind = NSClassFromString("BrightnessSystemClient") as? NSObject.Type,
              let keyboardKind = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        let client = existingClient ?? kind.init(), keyboard = keyboardKind.init()
        let reader = NSSelectorFromString("copyPropertyForKey:"), writer = NSSelectorFromString("setProperty:forKey:")
        let keyboardWriter = NSSelectorFromString("setProperty:withKey:keyboardID:")
        let idsReader = NSSelectorFromString("copyKeyboardBacklightIDs")
        guard PrivateInterface.matches(client, reader, PrivateInterface.copyProperty),
              PrivateInterface.matches(client, writer, PrivateInterface.setProperty),
              PrivateInterface.matches(client, keyboardWriter, PrivateInterface.setScopedProperty),
              PrivateInterface.matches(keyboard, idsReader, PrivateInterface.copyKeyboardIDs),
              let ids = keyboard.perform(idsReader)?.takeRetainedValue() as? [NSNumber], !ids.isEmpty else { return nil }
        typealias Setter = @convention(c) (AnyObject, Selector, AnyObject, NSString) -> Bool
        typealias KeyboardSetter = @convention(c) (AnyObject, Selector, AnyObject, NSString, UInt64) -> Bool
        func set(_ key: String, _ value: NSNumber) -> Bool {
            unsafeBitCast(client.method(for: writer), to: Setter.self)(client, writer, value, key as NSString)
        }
        let diagnostics = NativeLightSampleDiagnostics(source: .closedEffect)
        var lastSampleFailure: NativeLightSample.Failure?
        return Interface(sample: {
            lastSampleFailure = nil
            do {
                return try NativeLightSample.sample(client.perform(reader, with: "LEPWMState")?.takeRetainedValue())
            } catch let failure as NativeLightSample.Failure {
                lastSampleFailure = failure
                diagnostics.record(failure)
                return nil
            } catch { return nil }
        }, sampleFailure: { lastSampleFailure }, duration: { set("LEPWMFactorFadeDuration", NSNumber(value: $0)) }, logicalState: { set("DisplayLogicalState", NSNumber(value: $0)) }, keepKeyboardDark: {
            // On a real reopen leave keyboard policy to macOS. Never fake the
            // physical lid state here; that belongs to the safety watchdog.
            guard let closed = RuntimeServices.physicalLidClosed else { return false }
            if !closed { return true }
            var safe = true
            for id in ids {
                let restored = unsafeBitCast(client.method(for: keyboardWriter), to: KeyboardSetter.self)(client, keyboardWriter, NSNumber(value: true), "ClamshellUpdate", id.uint64Value)
                safe = restored && safe
            }
            return safe
        })
    }
}
