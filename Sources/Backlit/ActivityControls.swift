import SwiftUI
import CoreFoundation

protocol ActivitySampling {
    mutating func reset()
    mutating func sample(_ metric: ActivityMetric, now: TimeInterval, networkScaleMbps: Double) -> ActivityReading?
}

extension SystemActivitySampler: ActivitySampling {}

enum NetworkScale: Int, CaseIterable, Identifiable {
    case one = 1, five = 5, ten = 10, twentyFive = 25, fifty = 50, hundred = 100
    case twoFifty = 250, fiveHundred = 500, gigabit = 1000, twoGigabit = 2000
    case twoPointFiveGigabit = 2500, fiveGigabit = 5000, tenGigabit = 10000

    var id: Int { rawValue }

    static func load(_ raw: Any?) -> Self {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = Int(exactly: number.doubleValue) else { return .hundred }
        return Self(rawValue: value) ?? .hundred
    }
}

enum ActivityState: Equatable {
    case idle, measuring, unavailable, reading(ActivityReading)

    var level: Double {
        guard case .reading(let sample) = self else { return 0 }
        return Effects.clamp(sample.utilization)
    }

    var status: String {
        switch self {
        case .idle, .reading: return "System Activity"
        case .measuring: return "Measuring activity…"
        case .unavailable: return "Activity unavailable"
        }
    }
}

extension AppModel {
    func formattedNetworkRate(_ value: Double) -> String {
        // At 1 Mbps a single decimal rounds each direction by up to five
        // percentage points. Preserve small transfers on sensitive scales.
        let digits = value < 10 ? 3 : value < 100 ? 2 : 1
        let number = value.formatted(.number.precision(.fractionLength(1...digits)).locale(formattingLocale))
        return lf("{value} Mbps", arguments: ["value": number])
    }

    var formattedActivityLevel: String {
        let level = activityState.level
        if level > 0 && level < 0.01 {
            return level.formatted(.percent.precision(.fractionLength(0...2)).locale(formattingLocale))
        }
        return formattedPercent(level)
    }
}

struct ActivityControls: View {
    @ObservedObject var model: AppModel
    var compact = false

    private var descriptionKey: String {
        switch model.activityMetric {
        case .cpu: return "Brightness follows CPU usage across all cores."
        case .memory: return "Brightness follows the percentage of memory in use."
        case .network: return "Combined download and upload speed sets the brightness."
        }
    }

    private var metricPicker: some View {
        Picker(model.l("Metric"), selection: $model.activityMetric) {
            ForEach(ActivityMetric.allCases) { metric in
                Text(model.l(metric.title)).tag(metric)
            }
        }
    }

    private func rate(_ label: String, symbol: String, value: Double?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(value.map { model.formattedNetworkRate($0) } ?? "—").monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.l(label))
        .accessibilityValue(value.map { model.formattedNetworkRate($0) } ?? "—")
        .help(model.l(label))
    }

    private var reading: ActivityReading? {
        if case .reading(let sample) = model.activityState { return sample }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 16) {
            ViewThatFits(in: .horizontal) {
                metricPicker.labelsHidden().pickerStyle(.segmented).fixedSize(horizontal: true, vertical: false)
                metricPicker.pickerStyle(.menu)
            }
            .frame(maxWidth: .infinity)
            .controlSize(compact ? .small : .regular)
            VStack(spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text(model.l("Requested brightness")).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(model.formattedActivityLevel)
                        .font(.system(size: compact ? 14 : 26, weight: .medium)).monospacedDigit()
                }.accessibilityElement(children: .combine)
                ProgressView(value: model.activityState.level).tint(.primary).accessibilityHidden(true)
            }
            if model.activityMetric == .network {
                HStack {
                    rate("Download", symbol: "arrow.down", value: reading?.downloadMbps)
                    Spacer(minLength: 4)
                    rate("Upload", symbol: "arrow.up", value: reading?.uploadMbps)
                }.font(.system(size: compact ? 11 : 12))
                Picker(model.l("Full brightness at"), selection: $model.activityScale) {
                    ForEach(NetworkScale.allCases) { scale in
                        Text(model.lf("{value} Mbps", arguments: ["value": model.formattedInteger(scale.rawValue)])).tag(scale)
                    }
                }.pickerStyle(.menu).controlSize(.small)
            }
            if !compact {
                Text(model.l(descriptionKey)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12))
    }
}
