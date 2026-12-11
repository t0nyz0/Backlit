import Foundation

/// Short login-only retry window for a detected service with an unreadable
/// mapping. An unsafe tick cannot spend a probe or extend that window.
struct StartupLogoProbe {
    enum Admission: Equatable { case expired, wait, probe }
    private let expires: Double
    private var next: Double
    private var remaining = 8

    init(at time: Double) {
        next = time + 1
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
