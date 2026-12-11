import XCTest
@testable import Backlit

final class LogoIndicatorObservationTests: XCTestCase {
    func testRepeatingSleepAndWakeClearsOldStatusAndSamplesAfterConfirmedApply() {
        var observation = LogoIndicatorObservation()
        var postApplyReads = 0
        for _ in 0..<100 {
            observation.lifecycleTransition(resuming: false)
            XCTAssertNil(observation.enabled)
            observation.lifecycleTransition(resuming: true)
            XCTAssertNil(observation.takeRefresh(canPresent: false, observationChanged: false))
            XCTAssertTrue(observation.sample { false })

            // Neither a paused frame nor an unfinished apply consumes the
            // post-wake check, even if a previous frame was applied.
            XCTAssertFalse(observation.sampleAfterApply(awake: false, applied: true) {
                XCTFail("Should not sample a sleeping session")
                return nil
            })
            XCTAssertFalse(observation.sampleAfterApply(awake: true, applied: false) {
                XCTFail("Should not sample an unfinished apply")
                return nil
            })
            XCTAssertTrue(observation.sampleAfterApply(awake: true, applied: true) {
                postApplyReads += 1
                return true
            })
            XCTAssertEqual(observation.enabled, true)
            XCTAssertEqual(observation.takeRefresh(canPresent: true, observationChanged: true), true)
            XCTAssertNil(observation.takeRefresh(canPresent: true, observationChanged: false))
            XCTAssertFalse(observation.sampleAfterApply(awake: true, applied: true) {
                XCTFail("Should not resample on every animation frame")
                return nil
            })
        }
        XCTAssertEqual(postApplyReads, 100)
    }

    func testUnavailableWakeReadCanRecoverOnTheNextPeriodicSample() {
        var observation = LogoIndicatorObservation()
        observation.sample { true }
        observation.invalidate()
        XCTAssertNil(observation.enabled)
        XCTAssertTrue(observation.sampleAfterApply(awake: true, applied: true) { nil })
        XCTAssertNil(observation.enabled)
        XCTAssertFalse(observation.sample { nil })
        XCTAssertTrue(observation.sample { true })
        XCTAssertFalse(observation.sample { true })
        XCTAssertEqual(observation.enabled, true)
    }

    func testZeroOutputDoesNotTurnOnAfterWake() {
        var observation = LogoIndicatorObservation()
        observation.sample { true }
        observation.invalidate()
        XCTAssertTrue(observation.sampleAfterApply(awake: true, applied: true) { false })
        let status = LogoStatus(requested: 0, hardwareEnabled: observation.enabled,
                                controlling: true, lidClosed: false, preview: false)
        XCTAssertFalse(status.isUnavailable)
        XCTAssertEqual(status.level, 0)
        XCTAssertEqual(status.statusLabel, "Off")
    }

    func testUnchangedReadStillSignalsFirstConfirmedApply() {
        var observation = LogoIndicatorObservation()
        observation.sample { true }
        XCTAssertTrue(observation.sampleAfterApply(awake: true, applied: true) { true })
        XCTAssertFalse(observation.sample { true })
    }

    func testWakeRefreshSurvivesBlockedFramesAndUnchangedSnapshot() {
        var observation = LogoIndicatorObservation()
        observation.lifecycleTransition(resuming: true)
        observation.observedLidOrLockTransition(resuming: false)
        XCTAssertNil(observation.takeRefresh(canPresent: false, observationChanged: true))
        XCTAssertEqual(observation.takeRefresh(canPresent: true, observationChanged: false), true)
        XCTAssertNil(observation.takeRefresh(canPresent: true, observationChanged: false))
        XCTAssertEqual(observation.takeRefresh(canPresent: true, observationChanged: true), false)
    }

    func testNewSleepCancelsPendingWakeAndLidReopenWithoutSystemWakeRefreshes() {
        var observation = LogoIndicatorObservation()
        observation.lifecycleTransition(resuming: true)
        observation.lifecycleTransition(resuming: false)
        XCTAssertNil(observation.takeRefresh(canPresent: true, observationChanged: false))
        observation.observedLidOrLockTransition(resuming: true)
        XCTAssertEqual(observation.takeRefresh(canPresent: true, observationChanged: false), true)
    }

    func testTelemetryAgeTracksOnlyValidHardwareSamples() {
        var observation = LogoIndicatorObservation()
        observation.sample(at: 100) { false }
        XCTAssertEqual(observation.sampleAge(at: 101), 1)
        XCTAssertNil(observation.sampleAge(at: 99))
        XCTAssertNil(observation.sampleAge(at: .infinity))
        observation.sample(at: 103) { nil }
        XCTAssertNil(observation.sampleAge(at: 104))
        observation.sample(at: 105) { true }
        observation.lifecycleTransition(resuming: true)
        XCTAssertNil(observation.sampleAge(at: 106))
    }
}
