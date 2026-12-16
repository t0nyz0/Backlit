import XCTest
@testable import Backlit

final class IndependentLogoSourceTests: XCTestCase {
    final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original: [[Double]] = [[0, 0], [300, 300], [Double(Float.greatestFiniteMagnitude), 1000]]
        let store: FadeRecoveryStore
        let source: IndependentLogoSource
        let token: UUID
        var context = FadeSafetyContext(lidClosed: false, sleeping: false, locked: false, generation: 1)
        var mapping: [[Double]]
        var factor = 1.0
        var nits = 150.0
        var clock = 0.0
        var events: [String] = []
        var failMapping = false
        var failRefresh = false
        var invalidateOnMapping = false
        var refreshChangesMapping = false
        var waitForRefresh = false
        var stuckAfterRefresh = false
        var writeFailed = false
        lazy var hardware = LiveFadeHardware(interface: .init(
            context: { self.context }, keyboardIDs: { [7] }, keyboardState: { _ in 2 },
            duration: { self.events.append("duration:\($0)"); return true },
            logicalState: { self.events.append("state:\($0)"); self.factor = $0 == 2 ? 1 : 0; return true },
            keyboardLogicalState: { _, _ in self.events.append("keyboard"); return true }, keyboardClosed: { _ in self.events.append("closed-keyboard"); return true },
            factor: { self.factor }, logoEnabled: { self.factor > 0 && self.nits > 0 },
            mapping: { self.mapping }, setMapping: { value in
                self.events.append("mapping")
                let record = try? self.store.read()
                XCTAssertNotNil(record?.pendingBatch, "Mapping cannot precede durable write permission")
                XCTAssertTrue(record?.logoSource?.owns(value) == true)
                self.mapping = value
                if !self.waitForRefresh { self.nits = value[0][1] }
                if self.invalidateOnMapping { self.context = .init(lidClosed: true, sleeping: false, locked: false, generation: 2) }
                return !self.failMapping
            }, refreshMapping: {
                self.events.append("refresh")
                if !self.stuckAfterRefresh { self.nits = self.mapping[0][1] }
                self.factor = 1 // Worst case: native refresh resets the fade.
                if self.refreshChangesMapping { self.mapping = [[0, 42], [1000, 42]] }
                return !self.failRefresh
            }, now: { self.clock }, wait: { self.clock += $0 }))
        lazy var effect = ClosedLidEffect(interface: .init(sample: { .init(factor: self.factor, appliedNits: self.nits, multiplier: 1) },
            duration: { self.events.append("effect-duration:\($0)"); return true },
            logicalState: { self.events.append("effect-state:\($0)"); self.factor = $0 == 2 ? 1 : 0; return true }, keepKeyboardDark: { true }, now: { self.clock }))
        init() throws {
            mapping = original
            source = IndependentLogoSource(original: original)
            store = FadeRecoveryStore(directory: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            token = try store.prepare(parentPID: 123, context: context, keyboards: [7: 2], logoSource: source.recovery)
            try store.acknowledgeWatchdog(token: token, watchdogPID: 456, parentAlive: { _ in true })
        }
        func apply(_ level: Double, steady: Bool = false, peak: Double? = nil) throws -> FadeApplyResult {
            try FadeRuntime.applyPermittedFrame(level, closedLidRequested: false, frameInterval: 0.05,
                effect: effect, hardware: hardware, store: store, token: token, watchdogPID: 456,
                watchdogAlive: { true }, lidPermission: { false }, source: source,
                stableSourceLevel: steady ? level : peak, markWriteFailure: { self.writeFailed = true })
        }
        func restore() throws {
            try store.recover(token: token) {
                try FadeRuntime.restore($0, hardware: self.hardware, effect: self.effect, hadWriteFailure: self.writeFailed) { self.writeFailed = true }
            }
        }
    }
    func fixture() throws -> Fixture {
        let f = try Fixture(); addTeardownBlock { try FileManager.default.removeItem(at: f.directory) }; return f
    }
    func testDimNetworkChangesReuseTheCurveAndOffCancelsPendingBurst() throws {
        let f = try fixture()
        f.waitForRefresh = true
        var fade = NetworkFade()
        @discardableResult func frame(_ level: Double) throws -> FadeApplyResult {
            fade.update(output: level, at: f.clock)
            return try f.apply(level, peak: fade.ceiling)
        }
        try frame(0.00006)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.0125))
        f.events.removeAll()
        for value in [0.0001, 0.006, 0.004, 0.012, 0, 0.0002] {
            f.clock += 0.05
            try frame(value)
            XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.0125))
        }
        XCTAssertFalse(f.events.contains("mapping"))
        XCTAssertFalse(f.events.contains("refresh"))
        XCTAssertEqual(try frame(0.013), .waiting)
        f.clock += 0.13
        try frame(0.013)
        XCTAssertEqual(f.nits, 13, accuracy: 1e-8)
        XCTAssertEqual(try frame(1), .waiting)
        f.clock += 0.13
        try frame(1)
        XCTAssertEqual(f.nits, 1000)
        XCTAssertEqual(try frame(0.0002), .waiting)
        f.clock += 0.13
        try frame(0.0002)
        XCTAssertEqual(f.nits, 12.5)
        XCTAssertEqual(try frame(1), .waiting)
        _ = try f.apply(0, peak: 0)
        XCTAssertFalse(f.source.waitingForStableChange)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
        XCTAssertEqual(f.factor, 0, "Off must take effect even if the native baseline is stale")
        f.clock += 1
        f.events.removeAll()
        _ = try f.apply(0, peak: 0)
        XCTAssertFalse(f.events.contains("refresh"))
        XCTAssertEqual(f.nits * f.factor, 0)
        try f.restore()
        XCTAssertEqual(f.mapping, f.original)
    }

    func testRequestedCurveDoesNotDependOnScreenBaseline() throws {
        for native in [0.0, 150, 500] {
            let f = try fixture(); f.nits = native
            _ = try f.apply(0.75)
            XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.75))
            XCTAssertEqual(f.nits, 750)
        }
    }
    func testRefreshCanResetFactorWithoutExceedingRequestedSource() throws {
        for target in [0.0, 0.01, 0.5, 1] {
            let f = try fixture(); _ = try f.apply(target)
            XCTAssertEqual(f.mapping[0][1], target * 1000)
            XCTAssertLessThanOrEqual(f.mapping[0][1] * f.factor, target * 1000)
        }
    }
    func testChangedTargetUpdatesMappingWithoutRearmingRefresh() throws {
        let f = try fixture(); _ = try f.apply(0.5); f.events.removeAll()
        _ = try f.apply(0.8)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.8))
        XCTAssertFalse(f.events.contains("refresh"))
        let record = try f.store.read()
        XCTAssertEqual(record.logoSource?.previous, LogoSourceRecovery.curve(0.5))
        XCTAssertEqual(record.logoSource?.requested, LogoSourceRecovery.curve(0.8))
    }
    func testSteadySliderCoalescesPositiveChangesAndRefreshesTheSettledOutput() throws {
        let f = try fixture()
        f.waitForRefresh = true
        _ = try f.apply(1, steady: true)
        XCTAssertEqual(f.nits, 1000)
        f.events.removeAll()

        XCTAssertEqual(try f.apply(0.5, steady: true), .waiting)
        f.clock = 0.08
        XCTAssertEqual(try f.apply(0.25, steady: true), .waiting)
        f.clock = 0.16
        XCTAssertEqual(try f.apply(0.25, steady: true), .waiting)
        XCTAssertTrue(f.source.waitingForStableChange)
        XCTAssertTrue(f.events.isEmpty)
        XCTAssertEqual(f.nits, 1000)

        f.clock = 0.21
        XCTAssertEqual(try f.apply(0.25, steady: true), .applied)
        XCTAssertEqual(f.nits, 250)
        XCTAssertEqual(f.events.filter { $0 == "refresh" }.count, 1)
        XCTAssertFalse(f.source.waitingForStableChange)
        f.events.removeAll()
        _ = try f.apply(0.25, steady: true)
        XCTAssertTrue(f.events.isEmpty)
    }
    func testAcceptedRefreshWithOldFullNativeLevelDrivesFadeUntilLowerTargetIsObserved() throws {
        let f = try fixture()
        f.waitForRefresh = true
        _ = try f.apply(1, steady: true)
        _ = try f.apply(1, steady: true)
        f.stuckAfterRefresh = true
        XCTAssertEqual(try f.apply(0.25, steady: true), .waiting)
        f.clock = 0.2
        f.events.removeAll()
        XCTAssertEqual(try f.apply(0.25, steady: true), .waiting)
        XCTAssertEqual(f.nits, 1000)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.25))
        XCTAssertTrue(f.events.contains("effect-state:1"))
        f.factor = 0.25
        f.events.removeAll()
        XCTAssertEqual(try f.apply(0.25, steady: true), .applied)
        XCTAssertFalse(f.events.contains("refresh"))
        XCTAssertFalse(f.events.contains("mapping"))
        f.nits = 250 // Driver finally caught up. Never apply the reduction twice.
        f.factor = 0.25
        f.events.removeAll()
        _ = try f.apply(0.25, steady: true)
        XCTAssertTrue(f.events.contains("effect-state:2"))
        f.factor = 1
        XCTAssertEqual(try f.apply(0.25, steady: true), .applied)
    }

    func testStaleLowerNativeSourceCannotReportFullOutputAndRetryIsBounded() throws {
        let f = try fixture()
        f.waitForRefresh = true
        _ = try f.apply(0.25, steady: true)
        _ = try f.apply(0.25, steady: true)
        f.stuckAfterRefresh = true
        f.events.removeAll()
        _ = try f.apply(1, steady: true)
        for time in [0.2, 0.5, 1.0, 1.9, 2.1, 3.0, 6.0] {
            f.clock = time
            XCTAssertEqual(try f.apply(1, steady: true), .waiting)
        }
        XCTAssertEqual(f.events.filter { $0 == "refresh" }.count, 2)
        XCTAssertEqual(f.events.filter { $0 == "mapping" }.count, 1)
        f.nits = 1000
        XCTAssertEqual(try f.apply(1, steady: true), .applied)
    }

    func testStaleRetryChecksOwnershipAndRejectsAnUnconfirmedRefresh() throws {
        for lostOwnership in [true, false] {
            let f = try fixture()
            f.waitForRefresh = true
            f.stuckAfterRefresh = true
            _ = try f.apply(1, steady: true)
            f.clock = 0.1
            XCTAssertEqual(try f.apply(1, steady: true), .waiting)
            f.events.removeAll()
            f.clock = 2
            if lostOwnership { f.mapping = [[0, 42], [1000, 42]] }
            else { f.failRefresh = true }
            XCTAssertThrowsError(try f.apply(1, steady: true))
            XCTAssertEqual(f.events.contains("refresh"), !lostOwnership)
            XCTAssertFalse(f.events.contains("mapping"))
            XCTAssertEqual(f.writeFailed, !lostOwnership)
            XCTAssertNotNil(try f.store.read().pendingBatch)
        }
    }

    func testSmallDriftDuringHoldDoesNotDisconnectOrMaskAnActualStall() throws {
        for level in [0.25, 0.5, 0.75] {
            let f = try fixture()
            f.nits = 1000
            f.waitForRefresh = true
            f.stuckAfterRefresh = true
            XCTAssertEqual(try f.apply(level, steady: true), .waiting)
            f.factor = level
            XCTAssertEqual(try f.apply(level, steady: true), .applied)
            f.clock = 0.1
            f.factor = level - 0.022
            XCTAssertEqual(try f.apply(level, steady: true), .applied)
            f.clock = 0.6
            f.factor = level - 0.022
            XCTAssertEqual(try f.apply(level, steady: true), .waiting)
            f.factor = level
            XCTAssertEqual(try f.apply(level, steady: true), .applied)
            f.clock = 0.65
            f.factor = 1
            XCTAssertEqual(try f.apply(level, steady: true), .waiting)
            f.factor = level
            XCTAssertEqual(try f.apply(level, steady: true), .applied)
            _ = try f.apply(0, steady: true)
            f.factor = level - 0.022
            XCTAssertEqual(try f.apply(level, steady: true), .waiting)
        }
    }

    func testStaleBaselineCannotRaiseTheLimitOrDelayOff() throws {
        let f = try fixture()
        f.nits = 1000
        f.waitForRefresh = true
        f.stuckAfterRefresh = true
        _ = try f.apply(0.3, peak: 0.6)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.6))
        f.factor = 0.3
        f.events.removeAll()
        _ = try f.apply(0.3, peak: 0.6)
        XCTAssertEqual(f.events.last(where: { $0.hasPrefix("effect-state:") }), "effect-state:1")
        _ = try f.apply(0, peak: 0)
        XCTAssertEqual(f.factor, 0)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
        XCTAssertFalse(f.events.contains("refresh"))
    }
    func testSteadyOffSupersedesPendingRefresh() throws {
        let f = try fixture()
        _ = try f.apply(1, steady: true)
        f.events.removeAll()
        _ = try f.apply(0.25, steady: true)
        _ = try f.apply(0, steady: true)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
        XCTAssertEqual(f.factor, 0)
        XCTAssertFalse(f.events.contains("refresh"))
        XCTAssertFalse(f.source.waitingForStableChange)
    }
    func testBreatheChangesFadeFactorWithoutRewritingOrRefreshingThePeakCurve() throws {
        let f = try fixture()
        f.waitForRefresh = true
        _ = try f.apply(0.6, peak: 0.6)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.6))
        XCTAssertEqual(f.nits, 600)
        _ = try f.apply(0.6, peak: 0.6)
        f.events.removeAll()

        _ = try f.apply(0.15, peak: 0.6)
        XCTAssertTrue(f.events.contains("effect-state:1"))
        f.factor = 0.25
        _ = try f.apply(0.6, peak: 0.6)
        XCTAssertTrue(f.events.contains("effect-state:2"))
        XCTAssertFalse(f.events.contains("mapping"))
        XCTAssertFalse(f.events.contains("refresh"))
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.6))

        _ = try f.apply(0, peak: 0)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
        XCTAssertEqual(f.factor, 0)
    }
    func testProductionEffectCeilingsDistinguishPowerFromTemporaryDarkness() {
        for mode in GlowMode.allCases {
            XCTAssertEqual(Effects.sourceLevel(for: mode, enabled: false, brightness: 0.7, output: 0, batteryAnimating: true), 0)
        }
        XCTAssertEqual(Effects.sourceLevel(for: .steady, enabled: true, brightness: 0.7, output: 0.3, batteryAnimating: false), 0.3)
        XCTAssertEqual(Effects.sourceLevel(for: .battery, enabled: true, brightness: 0.1, output: 0.72, batteryAnimating: false), 0.72)
        XCTAssertEqual(Effects.sourceLevel(for: .battery, enabled: true, brightness: 0.1, output: 0, batteryAnimating: true), 1)
        for mode in [GlowMode.music, .agents, .breathe, .touch, .typing] {
            XCTAssertEqual(Effects.sourceLevel(for: mode, enabled: true, brightness: 0.7, output: 0, batteryAnimating: false), 0.7)
        }
    }
    func testAnimatedOutputUsesFactorWhenChangingCurveWouldLeaveNativeNitsStale() throws {
        for mode in [GlowMode.battery, .activity, .agents, .music, .breathe] {
            let f = try fixture()
            f.waitForRefresh = true
            let peak: Double = mode.hasAutomaticBrightness ? 1 : 0.6
            func frame(_ value: Double) throws {
                let ceiling = Effects.sourceLevel(for: mode, enabled: true, brightness: 0.6, output: value, batteryAnimating: true)
                _ = try f.apply(value, peak: ceiling)
            }
            try frame(peak)
            try frame(peak)
            f.events.removeAll()
            try frame(peak * 0.2)
            XCTAssertTrue(f.events.contains("effect-state:1"), mode.title)
            f.factor = 0.2
            try frame(peak)
            XCTAssertTrue(f.events.contains("effect-state:2"), mode.title)
            XCTAssertFalse(f.events.contains("mapping"), mode.title)
            XCTAssertFalse(f.events.contains("refresh"), mode.title)
            XCTAssertEqual(f.nits, peak * 1000)
        }
    }
    func testDarkStartDoesNotInstallPositiveSourceAndRepeatedBeatsReuseIt() throws {
        for mode in [GlowMode.battery, .activity, .music, .touch, .typing] {
            let f = try fixture()
            f.waitForRefresh = true
            let peak = Effects.sourceLevel(for: mode, enabled: true, brightness: 0.6, output: 0, batteryAnimating: true)
            _ = try f.apply(0, peak: peak)
            XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
            XCTAssertEqual(f.factor, 0)
            f.events.removeAll()
            _ = try f.apply(0, peak: peak)
            XCTAssertFalse(f.events.contains("refresh"))
            _ = try f.apply(peak, peak: peak)
            XCTAssertEqual(f.nits, peak * 1000)
            XCTAssertEqual(f.events.filter { $0 == "refresh" }.count, 1)
            f.events.removeAll()
            _ = try f.apply(0, peak: peak)
            XCTAssertEqual(f.factor, 0)
            _ = try f.apply(peak, peak: peak)
            XCTAssertEqual(f.factor, 1)
            XCTAssertFalse(f.events.contains("mapping"))
            XCTAssertFalse(f.events.contains("refresh"))
            _ = try f.apply(0, peak: 0)
            XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
            XCTAssertEqual(f.factor, 0)
        }
    }
    func testDarkFrameWithChangedCeilingCancelsPendingRefresh() throws {
        let f = try fixture()
        f.waitForRefresh = true
        _ = try f.apply(0.8, peak: 0.8)
        XCTAssertEqual(try f.apply(0.25, peak: 0.25), .waiting)
        f.events.removeAll()
        _ = try f.apply(0, peak: 0.25)
        XCTAssertFalse(f.source.waitingForStableChange)
        XCTAssertFalse(f.events.contains("refresh"))
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
        XCTAssertEqual(f.factor, 0)
        _ = try f.apply(0.25, peak: 0.25)
        XCTAssertEqual(f.nits, 250)
    }
    func testUnchangedTargetStillValidatesOwnership() throws {
        let f = try fixture(); _ = try f.apply(0.5); _ = try f.apply(0.5)
        f.mapping = [[0,42],[1000,42]]; f.events.removeAll()
        XCTAssertThrowsError(try f.apply(0.5)); XCTAssertTrue(f.events.isEmpty)
    }
    func testRejectedSetterThatMutatesRemainsRecoverable() throws {
        let f = try fixture(); f.failMapping = true
        XCTAssertThrowsError(try f.apply(0.5)); XCTAssertTrue(f.writeFailed)
        XCTAssertTrue(try f.store.read().logoSource!.owns(f.mapping))
        f.failMapping = false; try f.restore()
        XCTAssertEqual(f.mapping, f.original); XCTAssertTrue(f.store.completed(token: f.token))
    }
    func testSafetyChangeAfterMappingPreventsRefreshAndRestoresKeyboard() throws {
        let f = try fixture(); f.invalidateOnMapping = true
        XCTAssertThrowsError(try f.apply(0.5))
        XCTAssertFalse(f.events.contains("refresh")); XCTAssertTrue(f.events.contains("closed-keyboard"))
        XCTAssertNotNil(try f.store.read().pendingBatch)
    }
    func testRestoreFailureAfterOriginalWriteRetriesRefreshBeforeCompletion() throws {
        let f = try fixture(); _ = try f.apply(0.5); f.events.removeAll(); f.failRefresh = true
        XCTAssertThrowsError(try f.restore()); XCTAssertEqual(f.mapping, f.original)
        XCTAssertFalse(f.store.completed(token: f.token)); XCTAssertFalse(try f.store.read().effectsAllowed)
        f.failRefresh = false; f.events.removeAll(); try f.restore()
        XCTAssertTrue(f.events.contains("refresh")); XCTAssertTrue(f.store.completed(token: f.token))
    }
    func testRefreshChangingRestoredMappingCannotClearJournal() throws {
        let f = try fixture(); _ = try f.apply(0.5); f.refreshChangesMapping = true
        XCTAssertThrowsError(try f.restore()); XCTAssertFalse(f.store.completed(token: f.token))
    }
    func testOriginalMappingIsConfirmedBeforeUnblank() throws {
        let f = try fixture(); _ = try f.apply(0.5); f.events.removeAll(); try f.restore()
        XCTAssertLessThan(f.events.firstIndex(of: "mapping")!, f.events.firstIndex(of: "effect-state:2")!)
        XCTAssertEqual(f.mapping, f.original)
    }
    func testClosedRecoveryDoesNotRefreshOrUnblank() throws {
        let f = try fixture(); _ = try f.apply(0.5)
        f.context = .init(lidClosed: true, sleeping: false, locked: false, generation: 2)
        f.events.removeAll(); try f.restore()
        XCTAssertEqual(f.mapping, f.original)
        XCTAssertFalse(f.events.contains("refresh")); XCTAssertFalse(f.events.contains("state:2"))
    }
    func testUnacknowledgedWatchdogCannotWriteSource() throws {
        let f = try fixture(); try f.store.recover(token: f.token) { _ in }
        XCTAssertThrowsError(try f.apply(0.5)); XCTAssertTrue(f.events.isEmpty)
    }
    func testPositiveAfterZeroReappliesGatedNativeSource() throws {
        let f = try fixture(); _ = try f.apply(0.5); _ = try f.apply(0)
        f.waitForRefresh = true; f.events.removeAll()
        _ = try f.apply(0.7)
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0.7))
        XCTAssertEqual(f.nits, 700)
        XCTAssertTrue(f.events.contains("refresh"))
    }
    func testClosedOnlySessionCannotClaimIndependentMapping() {
        final class ClosedSession: FadeEffectSession {
            var needsAnimation = false
            func apply(_ brightness: Double, closedLidRequested: Bool, frameInterval: Double, stableSourceLevel: Double? = nil) throws -> FadeApplyResult { .applied }
            func restore() throws {}
        }
        let coordinator = FadeSessionCoordinator(physicalLid: { true }, makeSession: { _ in ClosedSession() })
        XCTAssertNoThrow(try coordinator.apply(0.5, closedLidRequested: true, frameInterval: 0.05))
        XCTAssertTrue(coordinator.hasSession)
        XCTAssertFalse(coordinator.ownsIndependentSource)
    }
    func testOldJournalWithoutSourceStillDecodes() throws {
        let f = try fixture()
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: f.store.url)) as! [String: Any]
        object.removeValue(forKey: "logoSource")
        let record = try JSONDecoder().decode(FadeRecoveryRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(record.logoSource)
    }

    private func fractionalTransition(stuck: Bool = true) throws -> Fixture {
        let f = try fixture()
        f.waitForRefresh = true
        _ = try f.apply(0.25, steady: true)
        XCTAssertEqual(try f.apply(0.25, steady: true), .applied)
        f.stuckAfterRefresh = stuck
        XCTAssertEqual(try f.apply(0.5, peak: 1), .waiting)
        f.clock = 0.2
        _ = try f.apply(0.5, peak: 1)
        XCTAssertEqual(f.nits, stuck ? 250 : 1000)
        f.events.removeAll()
        f.clock = 0.3
        f.factor = 0.5
        return f
    }

    func testFractionalRetryTracksTheCurveWhileTargetsMoveAndReplansAfterRefresh() throws {
        let f = try fractionalTransition()
        XCTAssertEqual(try f.apply(0.5, peak: 1), .applied)
        f.clock = 1.79
        f.factor = 0.5
        XCTAssertEqual(try f.apply(0.65, peak: 1), .applied)
        XCTAssertFalse(f.events.contains("refresh"))
        f.clock = 1.81
        f.stuckAfterRefresh = false
        f.factor = 0.2
        XCTAssertEqual(try f.apply(0.35, peak: 1), .applied)
        XCTAssertEqual(f.nits, 1000)
        // Before the retry the factor needed to rise. A refresh resets it
        // to full, so only a fresh sample can correctly choose a decline.
        XCTAssertEqual(f.events.last { $0.hasPrefix("effect-state:") }, "effect-state:1")
        XCTAssertEqual(f.events.filter { $0 == "refresh" }.count, 1)
        XCTAssertFalse(f.events.contains("mapping"))
    }

    func testFractionalRetryCancelsOnCatchUpOrAmbientLimitAndStaysCancelled() throws {
        // Cover delayed catch-up, a different native cap, and immediate success.
        for newBaseline: Double? in [1000, 350, nil] {
            let f = try fractionalTransition(stuck: newBaseline != nil)
            if let newBaseline {
                _ = try f.apply(0.5, peak: 1)
                f.nits = newBaseline
                f.clock = 1
                f.factor = 0.5
                _ = try f.apply(0.5, peak: 1)
            }
            f.nits = 250
            for time in [1.1, 2.2, 4.5] {
                f.clock = time
                f.factor = 0.5
                XCTAssertEqual(try f.apply(0.5, peak: 1), .applied)
            }
            XCTAssertFalse(f.events.contains("refresh"))
            XCTAssertFalse(f.events.contains("mapping"))
        }
    }

    func testFractionalRetryCannotRefreshDuringDarkFrameOrOff() throws {
        let f = try fractionalTransition()
        _ = try f.apply(0.5, peak: 1)
        for (time, peak) in [(2.0, 1.0), (3, 1), (4, 0), (6, 0)] {
            f.clock = time
            _ = try f.apply(0, peak: peak)
            XCTAssertEqual(f.factor, 0)
            XCTAssertFalse(f.events.contains("refresh"))
        }
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
    }

    func testFractionalRetryDoesNotOverrideAnExternalMapping() throws {
        let f = try fractionalTransition()
        _ = try f.apply(0.5, peak: 1)
        f.clock = 2
        f.mapping = [[0, 42], [1000, 42]]
        f.events.removeAll()
        XCTAssertThrowsError(try f.apply(0.5, peak: 1))
        XCTAssertTrue(f.events.isEmpty)
    }

    private func measuringTransition(explicitOff: Bool = false) throws -> Fixture {
        let f = try fixture()
        f.waitForRefresh = true
        _ = try f.apply(0.25, steady: true)
        XCTAssertEqual(try f.apply(0.25, steady: true), .applied)
        f.stuckAfterRefresh = true
        f.events.removeAll()
        for time in [0.1, 0.2] {
            f.clock = time
            _ = try f.apply(0, peak: 1)
        }
        if explicitOff {
            f.clock = 0.3
            _ = try f.apply(0, peak: 0)
        }
        XCTAssertEqual(f.mapping, LogoSourceRecovery.curve(0))
        XCTAssertEqual(f.factor, 0)
        XCTAssertFalse(f.events.contains("refresh"))
        f.clock = 1.2
        _ = try f.apply(0.5, peak: 1)
        XCTAssertEqual(f.nits, 250)
        XCTAssertEqual(f.events.filter { $0 == "refresh" }.count, 1)
        f.clock = 1.3
        f.factor = 0.5
        _ = try f.apply(0.5, peak: 1)
        f.events.removeAll()
        return f
    }

    func testFractionalRetrySurvivesInitialMeasuringFrames() throws {
        let f = try measuringTransition()
        f.clock = 2.7
        f.factor = 0.45
        _ = try f.apply(0.45, peak: 1)
        XCTAssertFalse(f.events.contains("refresh"))
        f.stuckAfterRefresh = false
        f.clock = 2.9
        f.factor = 0.45
        _ = try f.apply(0.45, peak: 1)
        XCTAssertEqual(f.nits, 1000)
        XCTAssertEqual(f.events.filter { $0 == "refresh" }.count, 1)
        XCTAssertFalse(f.events.contains("mapping"))
    }

    func testFractionalRetryAfterMeasuringCancelsOnCatchUpAmbientLimitOrExplicitOff() throws {
        // Off while already at zero, a different ambient cap, or catch-up.
        for newBaseline: Double? in [nil, 350, 1000] {
            let f = try measuringTransition(explicitOff: newBaseline == nil)
            if let newBaseline {
                f.clock = 2
                f.nits = newBaseline
                f.factor = 0.5
                _ = try f.apply(0.5, peak: 1)
            }
            f.nits = 250
            for time in [3.0, 5.0] {
                f.clock = time
                f.factor = 0.5
                _ = try f.apply(0.5, peak: 1)
            }
            XCTAssertFalse(f.events.contains("refresh"))
            XCTAssertFalse(f.events.contains("mapping"))
        }
    }

    func testReviewRegressionFractionalSourceShortfall() throws {
        let f = try fixture()
        f.waitForRefresh = true
        _ = try f.apply(0.25, steady: true)
        _ = try f.apply(0.25, steady: true)
        f.stuckAfterRefresh = true
        f.events.removeAll()
        _ = try f.apply(0.5, peak: 1)
        for time in [0.2, 0.3, 1.0, 2.1, 4.0] {
            f.clock = time
            f.factor = 0.5
            _ = try f.apply(0.5, peak: 1)
        }
        XCTAssertEqual(f.nits, 250)
        XCTAssertEqual(f.events.filter { $0 == "refresh" }.count, 2, "Expect a single guarded retry after a stale curve")
    }
}
