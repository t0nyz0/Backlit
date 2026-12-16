import XCTest
@testable import Backlit

@MainActor final class StartupLogoControlTests: XCTestCase {
    private final class Scenario {
        var now = 0.0
        var available = false
        var needsRecovery = false
        var shouldProbe = true
        var result: FadeApplyResult = .waiting
        var throwOnApply = false
        var probes = 0
        var frames: [Double] = []
        var observedEnabled: Bool? = true
        var readyOnProbe = 1
        var acquisitionFailures: [LogoDevice.AcquisitionNotReady] = []
        var afterProbe: (() -> Void)?
        var afterApply: (() -> Void)?

        func probe() -> Bool {
            probes += 1
            available = probes >= readyOnProbe
            afterProbe?()
            return available
        }

        func acquire() throws {
            guard !acquisitionFailures.isEmpty else { return }
            let failure = acquisitionFailures.removeFirst()
            if case .mappingUnavailable = failure { available = false }
            throw failure
        }

        func apply(_ brightness: Double, _ closed: Bool) throws -> FadeApplyResult {
            frames.append(brightness)
            if throwOnApply { throw RuntimeServices.failure("Fixture write failed") }
            afterApply?()
            return result
        }
    }

    private func withFixture(_ scenario: Scenario, enabled: Bool = true, _ verify: (AppModel) -> Void) {
        let suite = "local.backlit.startup-fixture." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(enabled, forKey: "enabled")
        defaults.set("steady", forKey: "mode")
        defaults.set(1.0, forKey: "brightness")
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {},
            hardwareApply: scenario.apply,
            recoveryEnvironment: .init(hardwareAvailable: { scenario.available },
                logoNeedsRecovery: { scenario.needsRecovery }, lidNeedsRecovery: { false },
                repairLid: { _ in XCTFail() }, acquireHardware: scenario.acquire),
            touchSources: [.screen], startupLogoProbeForTests: scenario.shouldProbe ? scenario.probe : nil,
            startupProbeClock: { scenario.now }, readLogoEnabledForTests: { scenario.observedEnabled })
        model.start()

        verify(model)
    }

    func testSavedBrightnessIsNotPresentedAsConnectedBeforeFirstAppliedFrame() {
        let scenario = Scenario()
        withFixture(scenario) { model in
            let preview = LogoPreview(model: model)
            XCTAssertEqual(model.brightness, 1.0)
            XCTAssertEqual(preview.statusHeading.status, "Connecting to your MacBook")
            XCTAssertFalse(preview.statusHeading.controlling)
            XCTAssertTrue(scenario.frames.isEmpty)
            scenario.now = 1
            model.tick()
            XCTAssertEqual(scenario.probes, 1)
            XCTAssertEqual(scenario.frames, [1])
            XCTAssertTrue(model.controlling, "A waiting frame can hold ownership")
            XCTAssertFalse(preview.statusHeading.controlling)
            XCTAssertEqual(preview.statusHeading.status, "Waiting for light output")
            XCTAssertEqual(model.logoStatus.level, 0)
            XCTAssertTrue(model.logoStatus.isUnavailable)
            scenario.result = .paused
            model.tick()
            XCTAssertFalse(preview.statusHeading.controlling)
            XCTAssertEqual(preview.statusHeading.status, "Light output paused")
            scenario.result = .applied
            model.tick()
            XCTAssertTrue(preview.statusHeading.controlling)
            XCTAssertEqual(preview.statusHeading.status, "Glowing")
            XCTAssertEqual(model.logoStatus.level, 1)
        }
    }

    func testSavedOnWaitsForTheLogoServiceToAppear() {
        let scenario = Scenario()
        scenario.readyOnProbe = 3
        scenario.result = .applied
        withFixture(scenario) { model in
            for time in [1.0, 2.0] {
                scenario.now = time
                model.tick()
                XCTAssertTrue(scenario.frames.isEmpty)
                XCTAssertFalse(model.logoConnectionConfirmed)
            }
            scenario.now = 3
            model.tick()
            XCTAssertEqual(scenario.probes, 3)
            XCTAssertEqual(scenario.frames, [1])
            XCTAssertTrue(model.enabled)
            XCTAssertTrue(model.logoConnectionConfirmed)
        }
    }

    func testMappingBecomingUnreadableBeforeAcquisitionRetriesAfterWake() {
        let scenario = Scenario()
        scenario.available = true
        scenario.result = .applied
        withFixture(scenario) { model in
            XCTAssertTrue(model.logoConnectionConfirmed)
            model.setPreviewInputSession(lidClosed: false, screenAsleep: true, systemAsleep: true)
            model.tick()
            XCTAssertFalse(model.controlling)
            scenario.acquisitionFailures = [.mappingUnavailable]

            model.setPreviewInputSession(lidClosed: false, screenAsleep: false)
            model.tick()
            XCTAssertFalse(model.controlling)
            XCTAssertFalse(model.logoConnectionConfirmed)
            XCTAssertNil(model.hardwareFailure)
            XCTAssertEqual(scenario.frames, [1])

            scenario.now = 1
            model.tick()
            XCTAssertEqual(scenario.probes, 1)
            XCTAssertEqual(scenario.frames, [1, 1])
            XCTAssertTrue(model.enabled)
            XCTAssertTrue(model.logoConnectionConfirmed)
        }
    }

    func testRepeatedPreOwnershipFailureDoesNotRenewTheRetryBudget() {
        let scenario = Scenario()
        scenario.available = true
        scenario.acquisitionFailures = Array(repeating: .mappingUnavailable, count: 20)
        withFixture(scenario) { model in
            for second in 1...9 {
                scenario.now = Double(second)
                model.tick()
            }
            XCTAssertEqual(scenario.probes, 8)
            XCTAssertTrue(scenario.frames.isEmpty)
            XCTAssertFalse(model.controlWanted)
            XCTAssertTrue(model.enabled)
            XCTAssertFalse(model.needsLightRecovery)
            XCTAssertEqual(model.notice, LogoDevice.AcquisitionNotReady.mappingUnavailable.localizedDescription)

            scenario.now = 30
            model.tick()
            XCTAssertEqual(scenario.probes, 8)

            scenario.acquisitionFailures.removeAll()
            scenario.result = .applied
            model.enabled = false
            model.enabled = true
            scenario.now = 31
            model.tick()
            XCTAssertEqual(scenario.probes, 9)
            XCTAssertEqual(scenario.frames, [1])
            XCTAssertTrue(model.logoConnectionConfirmed)
            XCTAssertNil(model.notice)
        }
    }

    func testExplicitOffCancelsPendingAcquisitionRetry() {
        for failure in [LogoDevice.AcquisitionNotReady.mappingUnavailable, .lidStateUnavailable] {
            let scenario = Scenario()
            scenario.available = true
            scenario.acquisitionFailures = [failure, failure]
            withFixture(scenario) { model in
                model.enabled = false
                scenario.now = 1
                model.tick()
                XCTAssertFalse(model.enabled)
                XCTAssertFalse(model.controlWanted)
                XCTAssertFalse(model.controlling)
                XCTAssertFalse(model.needsLightRecovery)
                XCTAssertEqual(scenario.probes, 0)
                XCTAssertTrue(scenario.frames.isEmpty)
                XCTAssertEqual(scenario.acquisitionFailures.count, 1)
            }
        }
    }

    func testFirstAppliedFrameWithoutEnableReadbackDoesNotClaimConnection() {
        let scenario = Scenario()
        scenario.available = true
        scenario.result = .applied
        scenario.observedEnabled = nil
        withFixture(scenario) { model in
            XCTAssertTrue(model.hardwareFrameConfirmed)
            XCTAssertFalse(model.logoConnectionConfirmed)
            XCTAssertTrue(model.logoStatus.isUnavailable)
            XCTAssertEqual(model.logoStatus.level, 0)
        }
    }

    func testEnablingResamplesAfterAnEarlierOffFrame() {
        let scenario = Scenario()
        scenario.available = true
        scenario.result = .applied
        scenario.observedEnabled = false
        withFixture(scenario, enabled: false) { model in
            XCTAssertEqual(scenario.frames, [0])
            XCTAssertEqual(model.logoStatus.statusLabel, "Off")

            scenario.afterApply = { [weak scenario] in scenario?.observedEnabled = true }
            model.enabled = true
            model.tick()

            XCTAssertEqual(scenario.frames, [0, 1])
            XCTAssertTrue(model.logoConnectionConfirmed)
            XCTAssertEqual(model.logoStatus.level, 1)
        }
    }

    func testFirstFrameAfterWaitingResamplesMissingReadback() {
        let scenario = Scenario()
        scenario.available = true
        scenario.result = .applied
        withFixture(scenario) { model in
            XCTAssertTrue(model.logoConnectionConfirmed)
            scenario.result = .waiting
            model.tick()
            XCTAssertFalse(model.logoConnectionConfirmed)

            scenario.result = .applied
            scenario.afterApply = { [weak scenario] in scenario?.observedEnabled = nil }
            model.tick()
            XCTAssertTrue(model.hardwareFrameConfirmed)
            XCTAssertFalse(model.logoConnectionConfirmed)
            XCTAssertTrue(model.logoStatus.isUnavailable)
        }
    }

    func testHardFirstApplyFailureDoesNotRetryAcquisitionOrClaimConnection() {
        let scenario = Scenario()
        scenario.throwOnApply = true
        withFixture(scenario) { model in
            scenario.now = 1
            model.tick()
            XCTAssertEqual(scenario.probes, 1)
            XCTAssertEqual(scenario.frames, [1])
            XCTAssertFalse(model.controlWanted)
            XCTAssertFalse(model.logoConnectionConfirmed)
            XCTAssertNotNil(model.hardwareFailure)
            scenario.now = 2
            model.tick()
            XCTAssertEqual(scenario.probes, 1)
            XCTAssertEqual(scenario.frames, [1])
        }
    }

    func testSleepStyleReleaseRequiresNewConfirmedFrame() {
        let scenario = Scenario()
        scenario.available = true
        scenario.result = .applied
        withFixture(scenario) { model in
            XCTAssertTrue(model.logoConnectionConfirmed)
            model.releaseHardware()
            XCTAssertFalse(model.logoConnectionConfirmed)
            XCTAssertEqual(model.logoStatus.level, 0)
            scenario.result = .waiting
            model.tick()
            XCTAssertTrue(model.controlling)
            XCTAssertFalse(model.logoConnectionConfirmed)
            XCTAssertTrue(model.logoStatus.isUnavailable)
            scenario.result = .applied
            model.tick()
            XCTAssertTrue(model.logoConnectionConfirmed)
            XCTAssertEqual(model.logoStatus.level, 1)
        }
    }

    func testSavedOffAndExplicitOffNeverTriggerStartupProbe() {
        let savedOff = Scenario()
        withFixture(savedOff, enabled: false) { model in
            savedOff.now = 1
            model.tick()
            XCTAssertEqual(savedOff.probes, 0)
            XCTAssertTrue(savedOff.frames.isEmpty)
        }
        let explicitOff = Scenario()
        withFixture(explicitOff) { model in
            model.enabled = false
            explicitOff.now = 1
            model.tick()
            XCTAssertEqual(explicitOff.probes, 0)
            XCTAssertTrue(explicitOff.frames.isEmpty)
        }
        let interleavedOff = Scenario()
        withFixture(interleavedOff) { model in
            interleavedOff.afterProbe = { model.enabled = false }
            interleavedOff.now = 1
            model.tick()
            interleavedOff.afterProbe = nil
            XCTAssertEqual(interleavedOff.probes, 1)
            XCTAssertTrue(interleavedOff.frames.allSatisfy { $0 == 0 })
        }
    }

    func testRecoveryJournalPreventsProbeAndDoesNotJoinLateAutomatically() {
        let scenario = Scenario()
        scenario.needsRecovery = true
        withFixture(scenario) { model in
            scenario.now = 1
            model.tick()
            XCTAssertEqual(scenario.probes, 0)
            XCTAssertFalse(model.controlWanted)
            scenario.needsRecovery = false
            scenario.now = 2
            model.tick()
            XCTAssertEqual(scenario.probes, 0)
            XCTAssertTrue(scenario.frames.isEmpty)
        }
    }

    func testTerminalDiscoveryNeverStartsAnAcquisitionTimer() {
        let scenario = Scenario()
        scenario.shouldProbe = false
        withFixture(scenario) { model in
            scenario.now = 1
            model.tick()
            XCTAssertEqual(scenario.probes, 0)
            XCTAssertTrue(scenario.frames.isEmpty)
        }
    }

    func testLoginProbeIsSpacedBoundedAndSkipsUnsafeTicks() {
        var probe = StartupLogoProbe(at: 100)
        XCTAssertEqual(probe.admission(at: 100, safe: true), .wait)
        XCTAssertEqual(probe.admission(at: 101, safe: false), .wait)
        for second in 102...109 {
            let time = Double(second)
            XCTAssertEqual(probe.admission(at: time, safe: true), .probe)
            if second < 109 { XCTAssertEqual(probe.admission(at: time + 0.5, safe: true), .wait) }
        }
        XCTAssertEqual(probe.admission(at: 110, safe: true), .expired)
        var sleeping = StartupLogoProbe(at: 0)
        XCTAssertEqual(sleeping.admission(at: 11, safe: false), .wait)
        XCTAssertEqual(sleeping.admission(at: 12, safe: true), .expired)
    }
}
