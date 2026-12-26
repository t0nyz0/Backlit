import Foundation

/// A failed observation is not permission to replay the last command.
/// Only a confirmed retirement of this exact session can end the wait.
struct TerminalRecovery {
    let token: UUID
    let failure: FadeTerminalObservationError
    private(set) var remaining = 5
    private var last: TimeInterval
    private var deadline: TimeInterval

    init?(token: UUID, failure: FadeTerminalObservationError, now: TimeInterval) {
        guard now.isFinite, now >= 0, now + 1 > now else { return nil }
        self.token = token
        self.failure = failure
        last = now
        deadline = now + 1
    }

    enum Decision { case wait, expired, check }
    mutating func decision(at now: TimeInterval, paused: Bool) -> Decision {
        guard now.isFinite, now >= last, remaining > 0 else { return .expired }
        last = now
        guard !paused, now >= deadline else { return .wait }
        remaining -= 1
        deadline = now + Double(1 << (5 - remaining))
        return .check
    }
}
