import Combine
import XCTest
@testable import Backlit

@MainActor final class TerminalRetryModelTests: XCTestCase {
    private enum Entry: CaseIterable { case frame, release, restoreButton }

    @MainActor private final class State {
        var now = 0.0
        var token: UUID? = UUID()
        var logoJournal = true
        var lidJournal = false
        var displayPaused: Bool? = false
        var applyError: Error?
        var restoreError: Error?
        var frames: [Double] = []
        var restores = 0
        var acquisitions = 0
        var acquisitionFailures = 0
        var endpointReady = true
        var endpointProbes = 0
        var duringEndpointCheck: (() -> Void)?
        var probes: [Double] = []
        var confirmed = false
        var duringProbe: (() -> Void)?
        var alerts: [String] = []
    }

    private func fixture(_ body: (AppModel, State) -> Void) {
        let name = "Backlit.TerminalRetry." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defaults.set("steady", forKey: "mode")
        defaults.set(1.0, forKey: "brightness")
        defaults.set(true, forKey: "enabled")
        let s = State()
        var environment = LightRecoveryEnvironment(hardwareAvailable: { true },
            logoNeedsRecovery: { s.logoJournal }, lidNeedsRecovery: { s.lidJournal },
            repairLid: { _ in XCTFail("Open-lid recovery must not change power settings") },
            acquireHardware: {
                s.acquisitions += 1
                if s.acquisitionFailures > 0 {
                    s.acquisitionFailures -= 1
                    throw LogoDevice.AcquisitionNotReady.mappingUnavailable
                }
                s.logoJournal = true
            })
        environment.openEndpointAvailable = {
            s.endpointProbes += 1
            s.duringEndpointCheck?()
            return s.endpointReady
        }
        environment.ownedTerminalToken = { s.token }
        environment.finishTerminalRecovery = { token, eligible in
            s.probes.append(s.now)
            guard s.token == token else { throw RuntimeServices.failure("Recovery owner changed") }
            XCTAssertTrue(eligible())
            s.duringProbe?()
            guard eligible(), s.confirmed else { return false }
            s.logoJournal = false
            s.token = nil
            return true
        }
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {
            s.restores += 1
            if let failure = s.restoreError { throw failure }
        }, hardwareApply: { level, _ in
            s.frames.append(level)
            if let failure = s.applyError { throw failure }
            return .applied
        }, recoveryEnvironment: environment, touchSources: [.screen],
            readLogoEnabledForTests: { true }, displayPauseForTests: { s.displayPaused },
            lowPowerForTests: { false })
        model.recoveryClock = { s.now }
        model.controlWanted = true
        model.controlling = true
        let errors = model.$error.compactMap { $0 }.sink { s.alerts.append($0) }
        defer {
            errors.cancel()
            s.duringProbe = nil
            s.duringEndpointCheck = nil
            model.controlWanted = false
            model.controlling = false
            defaults.removePersistentDomain(forName: name)
        }
        body(model, s)
    }

    private func interrupt(_ entry: Entry, _ model: AppModel, _ s: State) {
        switch entry {
        case .frame:
            s.applyError = FadeTerminalObservationError.factorUnavailable
            model.tick()
            s.applyError = nil
        case .release:
            s.restoreError = FadeTerminalObservationError.contextChanged
            model.releaseHardware()
        case .restoreButton:
            s.restoreError = FadeTerminalObservationError.factorUnavailable
            model.repairAndResume()
        }
        XCTAssertTrue(model.automaticRecoveryPending)
        XCTAssertFalse(model.lightReady)
        XCTAssertTrue(s.logoJournal)
        XCTAssertTrue(s.alerts.isEmpty)
        XCTAssertEqual(s.frames, entry == .frame ? [1] : [])
        XCTAssertEqual(s.restores, entry == .frame ? 0 : 1)
        s.frames.removeAll()
        s.restores = 0
    }

    func testVerifiedCleanupReleasesOwnerBeforeFreshFrameFromEachEntry() {
        for entry in Entry.allCases {
            fixture { model, s in
                interrupt(entry, model, s)
                s.now = 1
                model.tick()
                XCTAssertEqual(s.probes, [1])
                XCTAssertTrue(model.automaticRecoveryPending)
                XCTAssertTrue(s.logoJournal)
                s.confirmed = true
                s.duringProbe = { model.brightness = 0.37; model.tick() }
                s.now = 3
                model.tick()
                XCTAssertEqual(s.probes, [1, 3])
                XCTAssertTrue(s.alerts.isEmpty)
                XCTAssertEqual(s.restores, 0)
                XCTAssertFalse(s.logoJournal)
                XCTAssertFalse(model.automaticRecoveryPending)
                XCTAssertFalse(model.controlling)
                XCTAssertFalse(model.needsLightRecovery)
                XCTAssertFalse(model.lightReady)
                XCTAssertEqual(s.acquisitions, 0)
                XCTAssertTrue(s.frames.isEmpty)
                model.tick()
                XCTAssertEqual(s.acquisitions, 1)
                XCTAssertEqual(s.frames, [0.37])
                XCTAssertTrue(model.logoConnectionConfirmed)
                XCTAssertTrue(model.lightReady)
            }
        }
    }

    func testUnstableOutputIsBoundedAndDoesNotRepeatAlertsOrWrites() {
        fixture { model, s in
            interrupt(.restoreButton, model, s)
            let times = [1.0, 3, 7, 15, 31]
            for (index, time) in times.enumerated() {
                s.now = time - 0.01
                model.tick()
                XCTAssertEqual(s.probes.count, index)
                XCTAssertTrue(s.alerts.isEmpty)
                s.now = time
                model.tick()
            }
            for t in [32.0, 100, 1000] { s.now = t; model.tick() }
            XCTAssertEqual(s.probes, times)
            XCTAssertEqual(model.status, "Restore your light to continue")
            XCTAssertFalse(model.automaticRecoveryPending)
            XCTAssertTrue(model.needsLightRecovery)
            XCTAssertTrue(s.logoJournal)
            XCTAssertLessThanOrEqual(s.alerts.count, 1)
            XCTAssertTrue(s.frames.isEmpty)
            XCTAssertEqual(s.acquisitions, 0)
            XCTAssertEqual(s.restores, 0)
        }
    }

    func testUserOffBeforeOrDuringVerificationWithdrawsResume() {
        for during in [false, true] {
            fixture { model, s in
                interrupt(.restoreButton, model, s)
                s.confirmed = true
                if during { s.duringProbe = { model.enabled = false } }
                else { model.enabled = false }
                for t in [1.0, 3, 7, 15, 31, 100] { s.now = t; model.tick() }
                XCTAssertEqual(s.probes.count, during ? 1 : 0)
                XCTAssertFalse(model.enabled)
                XCTAssertFalse(model.automaticRecoveryPending)
                XCTAssertTrue(s.logoJournal, "Withdrawal must invalidate the proof callback")
                XCTAssertTrue(s.alerts.isEmpty)
                XCTAssertTrue(s.frames.isEmpty)
                XCTAssertEqual(s.acquisitions, 0)
                XCTAssertEqual(s.restores, 0)
            }
        }
    }

    func testQuitAndControlWithdrawalDoNotRearmTheRetainedSession() {
        for quitting in [true, false] {
            fixture { model, s in
                interrupt(.release, model, s)
                if quitting { XCTAssertFalse(model.prepareQuit()) } else { model.setControl(false) }
                s.confirmed = true
                for t in [1.0, 3, 7, 15, 31, 100] { s.now = t; model.tick() }
                XCTAssertTrue(s.logoJournal)
                XCTAssertFalse(model.automaticRecoveryPending)
                XCTAssertFalse(model.controlWanted)
                XCTAssertEqual(s.acquisitions, 0)
                XCTAssertTrue(s.probes.isEmpty)
                XCTAssertTrue(s.frames.isEmpty)
                XCTAssertTrue(s.alerts.isEmpty)
            }
        }
    }

    func testNewOwnerCannotCompleteOldRecovery() {
        fixture { model, s in
            interrupt(.release, model, s)
            s.token = UUID()
            s.confirmed = true
            for t in [1.0, 3, 7, 15, 31, 100] { s.now = t; model.tick() }
            XCTAssertTrue(s.logoJournal)
            XCTAssertFalse(model.automaticRecoveryPending)
            XCTAssertTrue(model.needsLightRecovery)
            XCTAssertTrue(s.frames.isEmpty)
            XCTAssertEqual(s.acquisitions, 0)
            XCTAssertEqual(s.restores, 0)
            XCTAssertLessThanOrEqual(s.alerts.count, 1)
        }
    }

    func testUnsafeOrUnreadableSessionWithholdsProbeAndOutput() {
        fixture { model, s in
            interrupt(.frame, model, s)
            s.confirmed = true
            s.now = 1
            s.displayPaused = nil
            model.tick()
            s.displayPaused = true
            model.tick()
            s.displayPaused = false
            model.setPreviewInputSession(lidClosed: true, screenAsleep: false)
            model.tick()
            model.setPreviewInputSession(lidClosed: false, locked: true, screenAsleep: false)
            model.tick()
            model.setPreviewInputSession(lidClosed: false, screenAsleep: true, systemAsleep: true)
            model.tick()
            model.setPreviewInputSession(lidClosed: false, screenAsleep: false, sessionActive: false)
            model.tick()
            XCTAssertTrue(s.probes.isEmpty)
            XCTAssertTrue(s.frames.isEmpty)
            XCTAssertEqual(s.acquisitions, 0)
            XCTAssertEqual(s.restores, 0)
            XCTAssertTrue(s.logoJournal)
            XCTAssertTrue(s.alerts.isEmpty)
            model.setPreviewInputSession(lidClosed: false, screenAsleep: false)
            model.tick()
            XCTAssertEqual(s.probes, [1])
            XCTAssertTrue(s.frames.isEmpty)
            model.tick()
            XCTAssertEqual(s.frames, [1])
        }
    }

    func testFreshAdmissionWaitsWhenDisplayBecomesUnknownAfterCleanup() {
        fixture { model, s in
            interrupt(.restoreButton, model, s)
            s.now = 1
            s.confirmed = true
            model.tick()
            XCTAssertFalse(model.controlling)
            s.displayPaused = nil
            model.tick()
            XCTAssertEqual(model.status, "Connecting to your MacBook")
            XCTAssertTrue(s.frames.isEmpty)
            XCTAssertEqual(s.acquisitions, 0)
            s.displayPaused = false
            model.tick()
            XCTAssertEqual(s.frames, [1])
        }
    }

    func testAcquisitionFailureCannotSkipAnotherEndpointAndSafetyCheck() {
        fixture { model, s in
            interrupt(.restoreButton, model, s)
            s.now = 1
            s.confirmed = true
            s.acquisitionFailures = 1
            model.tick()
            model.tick()
            XCTAssertEqual(s.acquisitions, 1)
            XCTAssertEqual(s.endpointProbes, 1)
            XCTAssertFalse(s.logoJournal)
            s.now = 2
            s.displayPaused = nil
            model.tick()
            XCTAssertEqual(s.endpointProbes, 1)
            s.displayPaused = false
            s.endpointReady = false
            model.tick()
            XCTAssertEqual(s.endpointProbes, 2)
            XCTAssertEqual(s.acquisitions, 1)
            XCTAssertTrue(s.frames.isEmpty)
            s.endpointReady = true
            s.now = 3
            model.tick()
            XCTAssertEqual(s.endpointProbes, 3)
            XCTAssertEqual(s.acquisitions, 2)
            XCTAssertEqual(s.frames, [1])
            XCTAssertTrue(s.alerts.isEmpty)
        }
    }

    func testPersistentLossOfEndpointOrServiceStopsWithoutNewJournal() {
        for readable in [true, false] {
            fixture { model, s in
                interrupt(.release, model, s)
                s.now = 1
                s.confirmed = true
                s.endpointReady = readable
                s.acquisitionFailures = 20
                model.tick()
                for t in 1...20 { s.now = Double(t); model.tick(); model.tick() }
                XCTAssertEqual(s.endpointProbes, 8)
                XCTAssertEqual(s.acquisitions, readable ? 8 : 0)
                XCTAssertFalse(s.logoJournal)
                XCTAssertFalse(model.controlling)
                XCTAssertFalse(model.controlWanted)
                XCTAssertTrue(s.frames.isEmpty)
                XCTAssertTrue(s.alerts.isEmpty)
                XCTAssertNotNil(model.notice)
            }
        }
    }

    func testWithdrawalBetweenCleanupAndReacquisitionBlocksNewFrame() {
        for off in [true, false] {
            fixture { model, s in
                interrupt(.release, model, s)
                s.now = 1
                s.confirmed = true
                model.tick()
                s.duringEndpointCheck = {
                    if off { model.enabled = false } else { model.setControl(false) }
                }
                for t in 1...12 { s.now = Double(t); model.tick() }
                XCTAssertEqual(s.endpointProbes, 1)
                XCTAssertEqual(s.acquisitions, 0)
                XCTAssertFalse(s.logoJournal)
                XCTAssertFalse(model.controlWanted)
                XCTAssertTrue(s.frames.isEmpty)
            }
        }
    }

    func testUnrelatedHardwareErrorWithIdenticalTextStaysManual() {
        fixture { model, s in
            s.restoreError = RuntimeServices.failure(FadeTerminalObservationError.factorUnavailable.localizedDescription)
            model.repairAndResume()
            s.confirmed = true
            for t in [1.0, 3, 7, 15, 31, 100] { s.now = t; model.tick() }
            XCTAssertFalse(model.automaticRecoveryPending)
            XCTAssertTrue(model.needsLightRecovery)
            XCTAssertEqual(s.restores, 1)
            XCTAssertEqual(s.alerts.count, 1)
            XCTAssertTrue(s.logoJournal)
            XCTAssertTrue(s.probes.isEmpty)
            XCTAssertTrue(s.frames.isEmpty)
        }
    }
}
