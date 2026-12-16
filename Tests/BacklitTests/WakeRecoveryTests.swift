import XCTest
import AppKit
@testable import Backlit

@MainActor final class WakeRecoveryTests: XCTestCase {
    func testProductionWorkspaceObserversRequireFreshReadbackOnWakeAndKeepSavedPower() async throws {
        for power in [true, false] {
            let suite = "Backlit.WorkspaceWake." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(power, forKey: "enabled")
            defaults.set("steady", forKey: "mode")
            defaults.set(0.72, forKey: "brightness")
            var frames: [Double] = []
            var restores = 0
            var ready = true
            let center = NotificationCenter()
            let model = AppModel(demo: true, defaults: defaults, hardwareRestore: { restores += 1 },
                hardwareApply: { level, _ in frames.append(level); return ready ? .applied : .waiting },
                recoveryEnvironment: .init(hardwareAvailable: { true }, logoNeedsRecovery: { false },
                    lidNeedsRecovery: { false }, repairLid: { _ in XCTFail() }),
                touchSources: [.screen], readLogoEnabledForTests: { ready ? power : nil })
            func send(_ name: Notification.Name) async {
                center.post(name: name, object: nil)
                // Drain the observer callback and its coalesced frame on the main queue.
                for _ in 0..<3 {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.async { continuation.resume() }
                    }
                }
            }
            model.start(observing: center)
            XCTAssertTrue(model.logoConnectionConfirmed)
            await send(NSWorkspace.willSleepNotification)
            XCTAssertFalse(model.logoConnectionConfirmed)
            XCTAssertGreaterThanOrEqual(restores, 1)
            frames.removeAll()
            await send(NSWorkspace.screensDidSleepNotification)
            await send(NSWorkspace.sessionDidResignActiveNotification)
            ready = false
            await send(NSWorkspace.didWakeNotification)
            await send(NSWorkspace.screensDidWakeNotification)
            XCTAssertTrue(frames.isEmpty)
            XCTAssertFalse(model.logoConnectionConfirmed)
            await send(NSWorkspace.sessionDidBecomeActiveNotification)
            XCTAssertFalse(model.logoConnectionConfirmed)
            ready = true
            model.tick()
            XCTAssertTrue(model.logoConnectionConfirmed)
            XCTAssertEqual(model.enabled, power)
            XCTAssertFalse(frames.isEmpty)
            XCTAssertTrue(frames.allSatisfy { $0 == (power ? 0.72 : 0) })
            XCTAssertFalse(model.needsLightRecovery)
            model.controlling = false
            model.controlWanted = false
        }
    }

    func testInterruptedSleepCleanupRetriesOnlyAfterWakeAndPreservesOffPreference() {
        let suite = "Backlit.WakeRecovery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var fail = true, restores = 0, writes = 0
        var now = 10.0
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {
            restores += 1
            if fail { throw RuntimeServices.failure("Safety state changed during restore") }
        }, hardwareApply: { level, _ in writes += 1; XCTAssertEqual(level, 0); return .applied })
        model.recoveryClock = { now }
        model.enabled = false; model.controlWanted = true; model.controlling = true
        model.setPreviewInputSession(lidClosed: false, screenAsleep: true, systemAsleep: true)
        model.releaseHardware()
        XCTAssertTrue(model.automaticRecoveryPending); XCTAssertTrue(model.controlWanted)
        XCTAssertTrue(model.controlling); XCTAssertEqual(restores, 1)
        for _ in 0..<10 { model.tick() }
        XCTAssertEqual(restores, 1); XCTAssertEqual(writes, 0)
        model.setPreviewInputSession(lidClosed: false, screenAsleep: false)
        model.tick()
        XCTAssertEqual(restores, 1, "Wake must respect the retry delay")
        now = 11; fail = false; model.tick()
        XCTAssertEqual(writes, 0, "The first fresh frame follows the completed recovery batch")
        model.tick()
        XCTAssertEqual(restores, 2); XCTAssertEqual(writes, 1)
        XCTAssertFalse(model.automaticRecoveryPending); XCTAssertTrue(model.controlWanted)
        XCTAssertFalse(model.enabled); XCTAssertNil(model.hardwareFailure)
        model.controlling = false
    }

    func testRepeatedRecoveryFailureIsBoundedAndNeverApplies() {
        let suite = "Backlit.WakeRecovery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var restores = 0, now = 0.0
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {
            restores += 1; throw RuntimeServices.failure("Endpoint still unknown")
        }, hardwareApply: { _, _ in XCTFail("Unverified cleanup cannot resume effects"); return .applied })
        model.recoveryClock = { now }; model.controlWanted = true; model.controlling = true
        model.setPreviewInputSession(lidClosed: false, screenAsleep: true)
        model.releaseHardware()
        model.setPreviewInputSession(lidClosed: false, screenAsleep: false)
        for time in [1.0, 1.1, 2, 2.1, 4, 10, 30] { now = time; model.tick() }
        XCTAssertEqual(restores, 4, "One interrupted release plus at most three awake retries")
        XCTAssertFalse(model.automaticRecoveryPending); XCTAssertFalse(model.controlWanted)
        XCTAssertTrue(model.controlling, "Failed cleanup retains ownership and recovery")
        XCTAssertEqual(model.hardwareFailure, "Endpoint still unknown")
        model.controlling = false
    }

    func testQuitNeverTreatsPendingRecoveryAsSuccessfulCleanup() {
        let suite = "Backlit.WakeRecovery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {
            throw RuntimeServices.failure("Cleanup has not been confirmed")
        })
        model.controlWanted = true; model.controlling = true
        model.setPreviewInputSession(lidClosed: false, screenAsleep: true)
        model.releaseHardware()
        XCTAssertTrue(model.automaticRecoveryPending)
        XCTAssertFalse(model.prepareQuit())
        XCTAssertTrue(model.controlling)
        model.controlling = false
    }
    func testExplicitControlWithdrawalCancelsPendingReconnect() {
        let suite = "Backlit.WakeRecovery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var restores = 0
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {
            restores += 1; throw RuntimeServices.failure("Cleanup pending")
        }, hardwareApply: { _, _ in XCTFail("Withdrawn control must not resume"); return .applied })
        model.controlWanted = true; model.controlling = true
        model.setPreviewInputSession(lidClosed: false, screenAsleep: true)
        model.releaseHardware(); XCTAssertTrue(model.automaticRecoveryPending)
        model.setControl(false)
        XCTAssertFalse(model.automaticRecoveryPending); XCTAssertFalse(model.reconnecting)
        model.setPreviewInputSession(lidClosed: false, screenAsleep: false)
        for _ in 0..<10 { model.tick() }
        XCTAssertEqual(restores, 2, "Withdrawal tries cleanup but never schedules a restart")
        XCTAssertFalse(model.controlWanted); model.controlling = false
    }

    func testRecoveryPreservesUnrelatedErrorAndPreventsReentrantFrames() {
        let suite = "Backlit.WakeRecovery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var fail = true, now = 0.0, writes = 0
        weak var observed: AppModel?
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {
            if fail { throw RuntimeServices.failure("Transition interrupted cleanup") }
            observed?.tick()
            XCTAssertEqual(writes, 0, "A recovery-pumped callback cannot apply")
        }, hardwareApply: { _, _ in writes += 1; return .applied })
        observed = model; model.recoveryClock = { now }
        model.controlWanted = true; model.controlling = true; model.error = "Unrelated update problem"
        model.setPreviewInputSession(lidClosed: false, screenAsleep: true)
        model.releaseHardware()
        model.setPreviewInputSession(lidClosed: false, screenAsleep: false)
        now = 1; fail = false; model.tick()
        XCTAssertEqual(writes, 0)
        model.tick()
        XCTAssertEqual(writes, 1); XCTAssertEqual(model.error, "Unrelated update problem")
        model.controlling = false
    }

    func testNativeDisplayPauseBeforeWorkspaceCallbackKeepsOwnedCleanup() {
        for switchOff in [false, true] {
            let suite = "Backlit.EarlyDisplay." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("music", forKey: "mode")
            defaults.set(true, forKey: "enabled")
            var now = 10.0, restores = 0, frames = 0
            var paused = false, shouldFail = true
            let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {
                restores += 1
                if shouldFail { throw RuntimeServices.failure("Transition during verified handback") }
            }, hardwareApply: { level, _ in
                frames += 1
                if paused { throw RuntimeServices.failure("Native frame reached a locked display") }
                if switchOff && frames > 1 { XCTAssertEqual(level, 0) }
                return .applied
            }, displayPauseForTests: { paused })
            model.recoveryClock = { now }
            model.controlWanted = true
            model.tick()
            XCTAssertEqual(frames, 1)
            paused = true
            // The fade layer sees lock before the main-queue workspace callback.
            model.tick()
            XCTAssertEqual(restores, 1)
            XCTAssertTrue(model.automaticRecoveryPending)
            XCTAssertTrue(model.controlWanted)
            XCTAssertNil(model.hardwareFailure)
            if switchOff { model.enabled = false }
            now += 2
            model.tick()
            XCTAssertEqual(frames, 1)
            XCTAssertEqual(restores, 1)
            model.setPreviewInputSession(lidClosed: false, locked: true, screenAsleep: true)
            model.tick()
            XCTAssertEqual(restores, 1)
            shouldFail = false
            paused = false
            model.setPreviewInputSession(lidClosed: false, screenAsleep: false)
            model.tick()
            XCTAssertEqual(restores, 2)
            XCTAssertEqual(frames, 1)
            model.tick()
            XCTAssertEqual(frames, 2)
            XCTAssertTrue(model.controlWanted)
            XCTAssertEqual(model.enabled, !switchOff)
            XCTAssertFalse(model.automaticRecoveryPending)
            XCTAssertNil(model.hardwareFailure)
            model.controlling = false
            model.controlWanted = false
        }
    }

    func testMidFrameDisplayPauseNeedsKnownWakeAndVerifiedCleanup() {
        let suite = "Backlit.MidFramePause." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var now = 0.0, reads: Bool? = false
        var frames = 0, restores = 0
        let model = AppModel(demo: true, defaults: defaults, hardwareRestore: {
            restores += 1
            if restores == 1 { throw RuntimeServices.failure("Handback still pending") }
        }, hardwareApply: { _, _ in
            frames += 1
            if frames == 2 {
                reads = nil
                throw NativeDisplayPause()
            }
            return .applied
        }, displayPauseForTests: { reads })
        model.recoveryClock = { now }
        model.mode = .steady
        model.controlWanted = true
        model.tick()
        model.tick()
        XCTAssertEqual(restores, 1)
        XCTAssertTrue(model.automaticRecoveryPending)
        XCTAssertFalse(model.logoConnectionConfirmed)
        XCTAssertNil(model.hardwareFailure)
        now += 2
        model.tick()
        XCTAssertEqual(restores, 1, "An unknown observation does not end a confirmed pause")
        reads = true
        model.tick()
        XCTAssertEqual(frames, 2)
        XCTAssertEqual(restores, 1)
        reads = false
        model.tick()
        XCTAssertEqual(restores, 2)
        XCTAssertEqual(frames, 2, "Cleanup cannot apply a stale frame")
        model.tick()
        XCTAssertEqual(frames, 3)
        XCTAssertNil(model.hardwareFailure)
        XCTAssertFalse(model.automaticRecoveryPending)
        model.controlling = false
        model.controlWanted = false
    }
}
