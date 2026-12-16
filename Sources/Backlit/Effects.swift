import Foundation

enum GlowMode: String, CaseIterable, Codable, Identifiable {
    case steady, breathe, battery, activity, music, agents, touch, typing
    var id: String { rawValue }
    var hasAutomaticBrightness: Bool { self == .battery || self == .activity }
    var title: String {
        switch self {
        case .touch: return "Trackpad"
        case .activity: return "System Activity"
        default: return rawValue.capitalized
        }
    }
    var symbol: String {
        switch self {
        case .steady: return "circle.fill"
        case .breathe: return "wind"
        case .battery: return "battery.75percent"
        case .activity: return "chart.bar.fill"
        case .music: return "waveform"
        case .agents: return "sparkles"
        case .touch: return "hand.tap"
        case .typing: return "keyboard"
        }
    }
}

enum AgentState: String, Codable { case waiting, working, attention }

struct EffectInput {
    var mode: GlowMode = .steady
    var enabled = true
    var brightness = 0.7
    var period = 6.0
    var battery = 1.0
    var activity = 0.0
    var audio = 0.0
    var intensity = 1.0
    var strobe = false
    var agent: AgentState = .waiting
    var away = false
    var touchDown = false
    var typingDown = false
}

enum Effects {
    static let breathingPeriodRange = 3.0...30.0

    /// A native curve change alone can leave the physical light at its old level.
    /// Drive animation through the fade factor under one stable open-lid ceiling.
    /// A static battery level is independent of the saved manual slider.
    static func sourceLevel(for mode: GlowMode, enabled: Bool, brightness: Double, output: Double,
                            batteryAnimating: Bool) -> Double {
        guard enabled else { return 0 }
        switch mode {
        case .steady: return clamp(output)
        case .battery: return batteryAnimating ? 1 : clamp(output)
        case .activity: return 1
        case .breathe, .music, .agents, .touch, .typing: return clamp(brightness)
        }
    }

    static func level(at time: Double, input: EffectInput) -> Double {
        guard input.enabled, time.isFinite else { return 0 }
        let base = clamp(input.brightness)
        let t = max(0, time)
        switch input.mode {
        case .steady: return base
        case .touch: return input.touchDown ? base : 0
        case .typing: return input.typingDown ? base : 0
        case .breathe:
            let cycle = input.period.isFinite ? max(breathingPeriodRange.lowerBound, min(breathingPeriodRange.upperBound, input.period)) : 6
            let phase = t.truncatingRemainder(dividingBy: cycle) / cycle
            return base * (0.04 + 0.96 * pow((1 - cos(2 * .pi * phase)) / 2, 1.5))
        case .battery: return clamp(input.battery)
        case .activity: return clamp(input.activity)
        case .music:
            let energy = clamp(input.audio * max(0.25, min(3, input.intensity)))
            return base * (input.strobe ? (energy > 0.5 ? 1 : 0) : energy)
        case .agents:
            switch input.agent {
            case .waiting: return base * 0.18
            case .working:
                let phase = t.truncatingRemainder(dividingBy: 2.4) / 2.4
                return base * (0.15 + 0.85 * (1 - cos(2 * .pi * phase)) / 2)
            case .attention:
                guard input.away else { return base * 0.5 }
                let phase = t.truncatingRemainder(dividingBy: 2)
                return base * ((phase < 0.13 || (phase >= 0.28 && phase < 0.41)) ? 1 : 0.08)
            }
        }
    }
    static func percent(_ value: Double) -> Int { Int((clamp(value) * 100).rounded()) }
    static func clamp(_ value: Double) -> Double { value.isFinite ? min(1, max(0, value)) : 0 }
}
