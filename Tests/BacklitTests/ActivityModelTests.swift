import XCTest
@testable import Backlit

final class ActivityModelTests: XCTestCase {
    private final class Probe: ActivitySampling {
        var samples = [ActivityMetric]()
        var scales = [Double]()
        var resets = 0
        var next: ActivityReading? = .init(utilization: 0.61)

        func reset() { resets += 1 }

        func sample(_ metric: ActivityMetric, now: TimeInterval, networkScaleMbps: Double) -> ActivityReading? {
            samples.append(metric)
            scales.append(networkScaleMbps)
            return next
        }
    }

    @MainActor private func fixture(_ body: (AppModel, Probe, UserDefaults) -> Void) {
        let name = "local.backlit.test.activity." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defaults.set(0.17, forKey: "brightness")
        let probe = Probe()
        let model = AppModel(demo: true, defaults: defaults, activitySampler: probe)
        defer {
            XCTAssertTrue(model.prepareQuit())
            defaults.removePersistentDomain(forName: name)
        }
        model.mode = .activity
        body(model, probe, defaults)
    }

    func testAllPercentagesUseTheFullRangeWithAFixedNativeCeiling() {
        var input = EffectInput()
        input.mode = .activity
        for manual in [0, 0.1, 0.5, 1, .nan] {
            input.brightness = manual
            for n in 0...100 {
                input.activity = Double(n) / 100
                for enabled in [true, false] {
                    input.enabled = enabled
                    let level = Effects.level(at: 1, input: input)
                    XCTAssertEqual(level, enabled ? input.activity : 0)
                    XCTAssertEqual(Effects.sourceLevel(for: .activity, enabled: enabled,
                        brightness: manual, output: level, batteryAnimating: false), enabled ? 1 : 0)
                }
            }
        }
        input.enabled = true
        for invalid in [-1, .nan, .infinity] {
            input.activity = invalid
            XCTAssertEqual(Effects.level(at: 1, input: input), 0)
        }
        input.activity = 1.5
        XCTAssertEqual(Effects.level(at: 1, input: input), 1)
    }

    @MainActor func testSelectedMetricOnlyAndNoFrameRatePolling() {
        fixture { model, probe, defaults in
            XCTAssertEqual(model.activityMetric, .cpu)
            for index in 0..<85 {
                XCTAssertEqual(model.effectOutput(at: Double(index) / 100), 0.61)
            }
            XCTAssertEqual(probe.samples, [.cpu])
            probe.next = .init(utilization: 0.98)
            XCTAssertEqual(model.effectOutput(at: 1), 0.98)
            model.activityMetric = .memory
            XCTAssertEqual(model.activityState, .idle)
            probe.next = .init(utilization: 0.42)
            XCTAssertEqual(model.effectOutput(at: 1.05), 0.42)
            model.activityMetric = .network
            probe.next = nil
            XCTAssertEqual(model.effectOutput(at: 1.1), 0)
            XCTAssertEqual(model.activityState, .measuring)
            XCTAssertEqual(probe.samples, [.cpu, .cpu, .memory, .network])
            XCTAssertEqual(probe.resets, 2)
            model.mode = .steady
            XCTAssertEqual(model.activityState, .idle)
            XCTAssertEqual(model.effectOutput(at: 2), 0.17)
            XCTAssertEqual(defaults.double(forKey: "brightness"), 0.17)
            XCTAssertEqual(probe.samples.count, 4)
        }
    }

    @MainActor func testScaleChangesReuseTheSameIntervalAndPreserveManualLevel() {
        fixture { model, probe, defaults in
            model.activityMetric = .network
            probe.next = .init(utilization: 0.4, downloadMbps: 32, uploadMbps: 8)
            XCTAssertEqual(model.effectOutput(at: 1), 0.4)
            XCTAssertEqual(probe.scales, [100])
            for scale in NetworkScale.allCases {
                model.activityScale = scale
                XCTAssertEqual(model.effectOutput(at: 1.1), min(1, 40 / Double(scale.rawValue)))
            }
            XCTAssertEqual(probe.scales, [100])
            model.activityScale = .fifty
            probe.next = .init(utilization: 0.1, downloadMbps: 3, uploadMbps: 2)
            XCTAssertEqual(model.effectOutput(at: 2), 0.1)
            XCTAssertEqual(probe.scales, [100, 50])
            XCTAssertEqual(defaults.integer(forKey: "activity.networkScaleMbps"), 50)
            model.enabled = false
            let relaunched = AppModel(demo: true, defaults: defaults, activitySampler: probe)
            XCTAssertEqual(relaunched.mode, .activity)
            XCTAssertEqual(relaunched.activityMetric, .network)
            XCTAssertEqual(relaunched.activityScale, .fifty)
            XCTAssertEqual(relaunched.brightness, 0.17)
            XCTAssertFalse(relaunched.enabled)
            XCTAssertEqual(relaunched.effectOutput(at: 4), 0)
            XCTAssertEqual(probe.samples.count, 2)
            XCTAssertTrue(relaunched.prepareQuit())
        }
    }

    func testBadNetworkPreferencesAlwaysReturnTo100Mbps() {
        for raw: Any? in [nil, 0, true, false, -1, 1.5, "1", 12345, Double.nan, Double.infinity] {
            XCTAssertEqual(NetworkScale.load(raw), .hundred)
        }
        for scale in NetworkScale.allCases { XCTAssertEqual(NetworkScale.load(scale.rawValue), scale) }
    }

    @MainActor func testStaleClockMissingReadAndPauseDoNotLeaveThePreviousLevelLit() {
        fixture { model, probe, _ in
            XCTAssertEqual(model.effectOutput(at: 1), 0.61)
            probe.next = nil
            XCTAssertEqual(model.effectOutput(at: 2), 0)
            XCTAssertEqual(model.activityState, .unavailable)
            probe.next = .init(utilization: 1)
            XCTAssertEqual(model.effectOutput(at: 3), 1)
            probe.next = nil
            XCTAssertEqual(model.effectOutput(at: 10), 0)
            XCTAssertEqual(model.activityState, .measuring)
            XCTAssertEqual(probe.resets, 1)
            XCTAssertEqual(model.effectOutput(at: 9), 0)
            XCTAssertEqual(probe.resets, 2)
            model.pausedReason = "Paused in Low Power Mode"
            probe.next = .init(utilization: 1)
            XCTAssertEqual(model.effectOutput(at: 11), 0)
            XCTAssertEqual(model.activityState, .idle)
            XCTAssertEqual(probe.samples.count, 5)
            model.pausedReason = nil
            XCTAssertEqual(model.effectOutput(at: 11.1), 1)
            model.enabled = false
            XCTAssertEqual(model.activityState, .idle)
            XCTAssertEqual(model.effectOutput(at: 13), 0)
            XCTAssertEqual(probe.samples.count, 6)
        }
    }

    @MainActor func testWakeOrUnlockAlwaysUsesAFreshBaselineAndNoReadsWhileInactive() {
        fixture { model, probe, _ in
            model.activityMetric = .network
            for interruption in 0..<4 {
                let start = Double(interruption) * 3
                probe.next = .init(utilization: 1)
                XCTAssertEqual(model.effectOutput(at: start), 1)
                model.setPreviewInputSession(lidClosed: false, locked: interruption == 0,
                    screenAsleep: interruption == 1, systemAsleep: interruption == 2, sessionActive: interruption != 3)
                for _ in 0..<4 { XCTAssertEqual(model.effectOutput(at: start + 1), 0) }
                XCTAssertEqual(model.activityState, .idle)
                model.setPreviewInputSession(lidClosed: false, screenAsleep: false)
                probe.next = nil
                XCTAssertEqual(model.effectOutput(at: start + 1.01), 0)
                XCTAssertEqual(model.activityState, .measuring)
            }
            XCTAssertEqual(probe.samples.count, 8)
        }
    }

    @MainActor func testRequestedLevelsReachHardwareApplyAndBridgeWithoutChangingManualSettings() {
        let name = "local.backlit.test.activity.apply." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let probe = Probe()
        var applied = [Double]()
        var pause = false
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {},
            hardwareApply: { value, _ in applied.append(value); return .applied },
            displayPauseForTests: { pause }, activitySampler: probe)
        defer { XCTAssertTrue(model.prepareQuit(reason: .systemSessionEnd)) }
        model.controlWanted = true
        model.brightness = 0
        model.mode = .activity
        for (metric, value) in zip(ActivityMetric.allCases, [0.18, 0.7, 1]) {
            model.activityMetric = metric
            probe.next = .init(utilization: value)
            model.tick()
            XCTAssertEqual(applied.last, value)
            XCTAssertEqual(model.apiState()["brightness"] as? Int, Int((value * 255).rounded()))
            XCTAssertEqual(model.agentLightState().manualBrightnessPercent, 0)
            XCTAssertEqual(model.agentLightState().calculatedOutputPercent, value * 100)
        }
        pause = true
        model.tick()
        XCTAssertEqual(model.activityState, .idle)
        XCTAssertEqual(probe.samples.count, 3)
        pause = false
        probe.next = nil
        model.tick()
        XCTAssertEqual(applied.last, 0)
        XCTAssertEqual(model.activityState, .measuring)
        model.enabled = false
        model.tick()
        XCTAssertEqual(applied.last, 0)
        XCTAssertEqual(model.activityState, .idle)
        XCTAssertEqual(probe.samples.count, 4)
    }
}
