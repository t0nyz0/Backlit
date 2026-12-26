import Foundation

/// Short retry window for discovering hardware and acquiring a clean session.
/// An unsafe tick cannot spend a probe or extend the window.
struct StartupLogoProbe {
    enum Admission: Equatable { case expired, wait, probe }
    private let expires: Double
    private var next: Double
    private var remaining = 8
    var acquisitionFailure: String?

    init(at time: Double, immediate: Bool = false) {
        next = immediate ? time : time + 1
        expires = time + 12
    }

    mutating func admission(at time: Double, safe: Bool) -> Admission {
        guard time.isFinite, time >= 0, remaining > 0, time < expires else { return .expired }
        guard safe, time >= next else { return .wait }
        remaining -= 1
        next = time + 1
        return .probe
    }
}
