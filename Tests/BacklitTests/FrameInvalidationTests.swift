import Combine
import XCTest
@testable import Backlit

final class FrameInvalidationTests: XCTestCase {
    private final class Probe: ActivitySampling {
        var utilization = 0.5
        var applications = 0
        var enabled = false
        var failApply = false

        func reset() {}

        func sample(_ metric: ActivityMetric, now: TimeInterval, networkScaleMbps: Double) -> ActivityReading? {
            ActivityReading(utilization: utilization)
        }
    }

    @MainActor private func withWarmActivity(_ body: (AppModel, Probe) -> Void) {
        let name = "local.backlit.test.frames." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let probe = Probe()
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {},
            hardwareApply: { level, _ in
                probe.applications += 1
                if probe.failApply { throw RuntimeServices.failure("Injected frame failure") }
                probe.enabled = level > 0
                return .applied
            },
            recoveryEnvironment: .init(hardwareAvailable: { true }, logoNeedsRecovery: { false },
                lidNeedsRecovery: { false }, repairLid: { _ in XCTFail("Unexpected lid repair") }),
            readLogoEnabledForTests: { probe.enabled }, displayPauseForTests: { false },
            lowPowerForTests: { false }, activitySampler: probe)
        defer { XCTAssertTrue(model.prepareQuit(reason: .systemSessionEnd)) }
        model.controlWanted = true
        model.mode = .activity
        model.tick()
        model.tick()
        XCTAssertFalse(model.lidRequested)
        XCTAssertTrue(probe.enabled)
        XCTAssertEqual(model.logoStatus.level, 0.5)
        body(model, probe)
    }

    @MainActor func testUnchangedActivityFramesApplyWithoutInvalidatingModel() {
        withWarmActivity { model, probe in
            var changes = 0
            let observation = model.objectWillChange.sink { _ in changes += 1 }
            defer { observation.cancel() }
            var icons = 0
            model.onIconChange = { icons += 1 }
            let before = probe.applications
            for _ in 0..<5 { model.tick() }
            XCTAssertEqual(probe.applications, before + 5)
            XCTAssertEqual(icons, 5)
            XCTAssertEqual(changes, 0, "Healthy frames without a lid request should not redraw the entire model")
        }
    }

    @MainActor func testMetricChangeAndZeroReadingEachNotifyThenSettle() {
        withWarmActivity { model, probe in
            var changes = 0
            let observation = model.objectWillChange.sink { _ in changes += 1 }
            defer { observation.cancel() }
            probe.utilization = 0
            model.activityMetric = .memory
            XCTAssertGreaterThan(changes, 0)
            changes = 0
            model.tick()
            XCTAssertGreaterThan(changes, 0, "The first zero reading must notify independently of metric selection")
            XCTAssertEqual(model.activityState, .reading(ActivityReading(utilization: 0)))
            XCTAssertFalse(probe.enabled)
            XCTAssertEqual(model.presentation.level, 0)
            changes = 0
            model.tick()
            XCTAssertEqual(changes, 0)
        }
    }

    @MainActor func testTypingPublishesOnlyOnTransitions() {
        withWarmActivity { model, _ in
            model.mode = .typing
            var changes = 0
            let observation = model.objectWillChange.sink { _ in changes += 1 }
            defer { observation.cancel() }
            for value in [true, false] {
                changes = 0
                model.setPreviewInput(typing: value, blinking: false, away: false)
                XCTAssertGreaterThan(changes, 0)
                changes = 0
                model.setPreviewInput(typing: value, blinking: false, away: false)
                XCTAssertEqual(changes, 0)
            }
        }
    }

    @MainActor func testCompletionStatusNotifiesEvenWhenBrightnessStaysAtFull() {
        withWarmActivity { model, _ in
            model.mode = .battery
            model.tick()
            model.batteryOptions.chargingStyle = .steady
            model.batteryOptions.readyEnabled = true
            model.batteryOptions.readyThreshold = 0.8
            model.batteryOptions.readyStyle = .glow
            model.batteryOptions.readyDuration = 1
            let now = ProcessInfo.processInfo.systemUptime
            model.updateBattery(.init(level: 0.79, externalPower: true, activelyCharging: true))
            _ = model.effectOutput(at: now - 3)
            model.updateBattery(.init(level: 0.8, externalPower: true, activelyCharging: true))
            XCTAssertEqual(model.effectOutput(at: now - 2), 1)
            XCTAssertEqual(model.status, "Charge-ready signal")
            var changes = 0
            let observation = model.objectWillChange.sink { _ in changes += 1 }
            defer { observation.cancel() }
            model.tick()
            XCTAssertTrue(model.chargeReady)
            XCTAssertEqual(model.status, "Steady while plugged in")
            XCTAssertGreaterThan(changes, 0)
            changes = 0
            model.tick()
            XCTAssertEqual(changes, 0)
        }
    }

    @MainActor func testHardwareFailureStillInvalidatesModel() {
        withWarmActivity { model, probe in
            var changes = 0
            let observation = model.objectWillChange.sink { _ in changes += 1 }
            defer { observation.cancel() }
            probe.failApply = true
            model.tick()
            XCTAssertNotNil(model.hardwareFailure)
            XCTAssertFalse(model.controlWanted)
            XCTAssertGreaterThan(changes, 0)
        }
    }
}
