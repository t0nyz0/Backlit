import XCTest
@testable import Backlit

final class ClamshellPauseTests: XCTestCase {
    private typealias Driver = FadeFrameOutcomeTests.Fixture
    private typealias State = AutomaticFadeRecoveryIntegrationTests.Fixture
    private typealias Session = AutomaticFadeRecoveryIntegrationTests.Session

    private func fixture() throws -> (State, Driver) {
        let state = try State(), driver = try Driver()
        addTeardownBlock {
            try FileManager.default.removeItem(at: state.directory)
            try FileManager.default.removeItem(at: driver.directory)
        }
        driver.context = .init(lidClosed: true, sleeping: false, locked: false, generation: 1)
        try driver.store.setClosedLidRequested(token: driver.token, value: true)
        return (state, driver)
    }

    private func owner(_ state: State, _ driver: Driver, replacement: Session = Session()) -> FadeSessionCoordinator {
        var sessions: [any FadeEffectSession] = [driver, replacement]
        let adapter = AutomaticFadeRecovery(store: state.store, intent: { state.intent },
            clock: { .init(boot: state.boot, seconds: state.now) },
            verify: { try driver.store.verifiedRetirement(token: $0) })
        return FadeSessionCoordinator(physicalLid: { state.lidClosed }, now: { state.now },
            durableRecovery: adapter, makeSession: { _ in
                guard !sessions.isEmpty else { throw RuntimeServices.failure("Unexpected extra admission") }
                return sessions.removeFirst()
            })
    }
    private func frame(_ owner: FadeSessionCoordinator, _ level: Double = 1, closed: Bool = true) throws -> FadeApplyResult {
        try owner.apply(level, closedLidRequested: closed, frameInterval: 0.05)
    }
    private func beginEndpoint(_ owner: FadeSessionCoordinator, _ driver: Driver) throws {
        driver.sample = .init(factor: 0, appliedNits: 12.5, multiplier: 1)
        XCTAssertEqual(try frame(owner), .waiting)
        XCTAssertNotNil(try driver.store.read().pendingBatch)
        driver.sample = .init(factor: 0, appliedNits: 0, multiplier: 1)
        driver.now = 3
    }

    func testTimeoutDuringOrdinaryCloseDoesNotLatchOnFinalRetirement() throws {
        var closed = false, time = 0.0, made = 0
        let owner = FadeSessionCoordinator(physicalLid: { closed }, now: { time }, makeSession: { _ in
            made += 1
            let s = Session()
            if made <= 4 { s.failure = FadeSessionInterruption.outputTimeout("endpoint") }
            s.cleanup = { if made == 4 { closed = true } }
            return s
        })
        for advance in [1.0, 2, 4] {
            XCTAssertEqual(try frame(owner, closed: false), .waiting)
            time += advance
        }
        XCTAssertEqual(try frame(owner, closed: false), .paused)
        XCTAssertFalse(owner.automaticRecoveryPending)
        XCTAssertFalse(owner.needsAnimation)
        for _ in 0..<20 { XCTAssertEqual(try frame(owner, closed: false), .paused) }
        XCTAssertEqual(made, 4)
        closed = false
        XCTAssertEqual(try frame(owner, closed: false), .applied)
        closed = true
        XCTAssertEqual(try frame(owner, closed: false), .paused)
        closed = false
        XCTAssertEqual(try frame(owner, closed: false), .applied)
        XCTAssertEqual(made, 6)
    }

    func testGatedEndpointRetiresOnceAndRequiresStableSourceReturn() throws {
        let (state, driver) = try fixture()
        let next = Session(), controller = owner(state, driver, replacement: next)
        let intent = state.intent
        try beginEndpoint(controller, driver)
        XCTAssertEqual(try frame(controller), .paused)
        XCTAssertTrue(try driver.store.verifiedRetirement(token: driver.token))
        XCTAssertNil(try state.store.snapshot())
        XCTAssertFalse(controller.hasSession)
        XCTAssertFalse(controller.automaticRecoveryPending)
        XCTAssertFalse(controller.needsAnimation)
        let writes = driver.events
        for _ in 0..<10 {
            state.now += 1
            XCTAssertEqual(try frame(controller), .paused)
        }
        driver.sample = .init(factor: 0, appliedNits: 12.5, multiplier: 1)
        state.now += 1
        XCTAssertEqual(try frame(controller), .paused)
        driver.permission = false
        state.now += 1
        XCTAssertEqual(try frame(controller), .paused)
        driver.permission = true
        state.now += 1
        XCTAssertEqual(try frame(controller), .paused)
        XCTAssertEqual(try frame(controller), .paused)
        XCTAssertEqual(next.frames, 0)
        state.now += 1
        XCTAssertEqual(try frame(controller), .applied)
        XCTAssertEqual(driver.events, writes)
        XCTAssertEqual(next.frames, 1)
        XCTAssertEqual(state.intent, intent)
    }

    func testOpenAfterMissingBaselineReacquiresWithoutWaitingOrClaimingOutput() throws {
        let (state, driver) = try fixture()
        let next = Session(), controller = owner(state, driver, replacement: next)
        driver.sample = nil
        driver.sampleFailure = .init(field: .appliedNits, reason: .missing)
        XCTAssertEqual(try frame(controller), .waiting)
        driver.now = 3
        XCTAssertEqual(try frame(controller), .paused)
        XCTAssertTrue(driver.events.isEmpty)
        state.lidClosed = false
        XCTAssertEqual(try frame(controller), .applied)
        XCTAssertEqual(next.frames, 1)
        XCTAssertNil(try state.store.snapshot())
    }

    func testOffOrReplacementIntentDuringPauseCannotRearmOldChoice() throws {
        let (state, driver) = try fixture()
        let next = Session(), controller = owner(state, driver, replacement: next)
        try beginEndpoint(controller, driver)
        XCTAssertEqual(try frame(controller), .paused)
        driver.sample = .init(factor: 0, appliedNits: 12.5, multiplier: 1)
        let count = driver.events.count
        for _ in 0..<4 {
            state.now += 1
            XCTAssertEqual(try frame(controller, 0), .paused)
        }
        state.intent = nil
        XCTAssertEqual(try frame(controller), .paused)
        state.intent = .init(duration: .init())
        XCTAssertEqual(try frame(controller), .paused)
        XCTAssertEqual(try frame(controller, 0, closed: false), .paused)
        XCTAssertEqual(driver.events.count, count)
        XCTAssertEqual(next.frames, 0)
    }

    func testPositiveSourceMismatchAndOffStillUseFailureBudget() throws {
        for level in [0.0, 1] {
            let (state, driver) = try fixture()
            let controller = owner(state, driver)
            driver.sample = .init(factor: level == 0 ? 0.0000009 : 0, appliedNits: level == 0 ? 0 : 12.5, multiplier: 1)
            XCTAssertEqual(try frame(controller, level), .waiting)
            driver.now = 3
            XCTAssertEqual(try frame(controller, level), .waiting)
            XCTAssertTrue(controller.automaticRecoveryPending)
            XCTAssertEqual(try state.store.snapshot()?.reason, .outputTimeout)
        }
    }

    func testUnknownOrOpenLidSleepLockAndMissingGrantDoNotProveGating() throws {
        let (_, driver) = try fixture()
        for context in [nil, FadeSafetyContext(lidClosed: false, sleeping: false, locked: false, generation: 1),
                        .init(lidClosed: true, sleeping: true, locked: false, generation: 1),
                        .init(lidClosed: true, sleeping: false, locked: true, generation: 1)] {
            driver.context = context
            XCTAssertNil(try driver.verifiedSourceGate())
        }
        driver.context = .init(lidClosed: true, sleeping: false, locked: false, generation: 1)
        driver.permission = false
        XCTAssertNil(try driver.verifiedSourceGate())
        driver.permission = true
        driver.sample = .init(factor: 0, finalNits: 0)
        XCTAssertThrowsError(try driver.verifiedSourceGate())
        driver.sample = .init(factor: .nan, appliedNits: 0, multiplier: 1)
        XCTAssertThrowsError(try driver.verifiedSourceGate())
        XCTAssertThrowsError(try FadeRuntime.sourceGate(hardware: driver.hardware, effect: driver.effect,
            store: driver.store, token: UUID(), watchdogPID: 456, watchdogAlive: { true }, permitted: { true }))
        XCTAssertTrue(driver.events.isEmpty)
    }

    func testChangedReceiptAndMalformedSourceAfterPauseRemainFailures() throws {
        for wrongOwner in [false, true] {
            let (state, driver) = try fixture()
            let controller = owner(state, driver)
            try beginEndpoint(controller, driver)
            XCTAssertEqual(try frame(controller), .paused)
            if wrongOwner {
                _ = try driver.store.prepare(parentPID: 777, context: driver.context!, keyboards: [7: 2])
            } else {
                driver.sample = .init(factor: .nan, appliedNits: 0, multiplier: 1)
            }
            state.now += 1
            XCTAssertThrowsError(try frame(controller))
            XCTAssertFalse(controller.hasSession)
        }
    }

    func testMissingNitsDoesNotHideMalformedMultiplier() {
        XCTAssertThrowsError(try NativeLightSample.sample(["Factor": 0, "NitsMultiplier": -1])) {
            XCTAssertEqual(($0 as? NativeLightSample.Failure)?.reason, .negative)
        }
    }

    func testPositiveEndpointMismatchWhileOpenStillExhaustsTheBudget() throws {
        var now = 0.0
        let controller = FadeSessionCoordinator(physicalLid: { false }, now: { now }, makeSession: { _ in
            let bad = Session()
            bad.failure = FadeSessionInterruption.outputTimeout("unconfirmed endpoint")
            return bad
        })
        for advance in [1.0, 2, 4] {
            XCTAssertEqual(try frame(controller, closed: false), .waiting)
            now += advance
        }
        XCTAssertThrowsError(try frame(controller, closed: false)) {
            XCTAssertEqual($0.localizedDescription, "unconfirmed endpoint")
        }
    }

    func testWriteFailureWithRacingCloseRemainsAnError() throws {
        let (state, driver) = try fixture()
        state.lidClosed = false
        let controller = owner(state, driver)
        driver.context = .init(lidClosed: false, sleeping: false, locked: false, generation: 2)
        driver.sample = .init(factor: 0, appliedNits: 12.5, multiplier: 1)
        driver.onLogicalState = { _ in state.lidClosed = true; return false }
        XCTAssertThrowsError(try frame(controller, closed: false))
        XCTAssertTrue(driver.hadWriteFailure)
        XCTAssertTrue(controller.hasSession)
        XCTAssertNotNil(try driver.store.read().pendingBatch)
    }

    func testCleanupFailureRetainsJournalAndNeverReportsPause() throws {
        let (state, driver) = try fixture()
        let controller = owner(state, driver)
        try beginEndpoint(controller, driver)
        driver.rejected = "recovery:state:1"
        XCTAssertThrowsError(try frame(controller))
        XCTAssertTrue(controller.hasSession)
        XCTAssertEqual(try driver.store.read().token, driver.token)
        XCTAssertNil(try state.store.snapshot())
    }

    @MainActor func testModelRetainsSteadyBrightnessAndReportsPauseWithoutRestoreNotice() throws {
        let (state, driver) = try fixture()
        let next = Session(), controller = owner(state, driver, replacement: next)
        let suite = "Backlit.Clamshell." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var lastLevel: Double?
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {}, hardwareApply: { level, _ in
            lastLevel = level
            return try controller.apply(level, closedLidRequested: true, frameInterval: 0.05)
        }, recoveryEnvironment: .init(hardwareAvailable: { true }, logoNeedsRecovery: { false },
                                      lidNeedsRecovery: { false }, repairLid: { _ in }))
        defer { model.controlling = false }
        model.mode = .steady
        model.brightness = 1
        model.controlWanted = true
        model.tick()
        driver.now = 3
        model.tick()
        XCTAssertFalse(model.lightReady)
        XCTAssertNil(model.notice)
        XCTAssertTrue(model.controlWanted)
        XCTAssertEqual(model.brightness, 1)
        XCTAssertEqual(model.status, "Light output paused")
        XCTAssertEqual(model.agentLightState().applicationResult, "paused")
        XCTAssertEqual(model.logoStatus.detail, "Light output paused")
        XCTAssertEqual(model.logoStatus.level, 0)
        XCTAssertFalse(model.logoConnectionConfirmed)
        XCTAssertEqual(LogoPreview(model: model).statusHeading.status, "Light output paused")
        model.enabled = false
        model.tick()
        XCTAssertEqual(lastLevel, 0)
        XCTAssertEqual(next.frames, 0)
        state.lidClosed = false
        model.tick()
        XCTAssertEqual(lastLevel, 0)
        XCTAssertNil(model.notice)
    }
}
