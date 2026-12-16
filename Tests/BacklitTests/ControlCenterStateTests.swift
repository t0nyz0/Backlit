#if BACKLIT_CONTROL_CENTER
import XCTest
@testable import Backlit

final class ControlCenterStateTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_000)
    @MainActor func testNativeIntentAndSnapshotRoundTripRejectsStaleAndStoppedHost() async throws {
        guard #available(macOS 27.0, *) else { throw XCTSkip("Native Backlit intent requires macOS 27") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(BacklitControlState.filename)
        let suite = "local.backlit.test.controlcenter." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            BacklitControlBridge.setPower = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        defaults.set("steady", forKey: "mode")
        let ready = ExternalControlContext(hardwareAvailable: true, controlWanted: true,
            controlling: true, availableModes: GlowMode.allCases)
        let model = AppModel(demo: true, defaults: defaults, externalControlObservation: { ready })
        var publication = BacklitControlPublication()
        var clock = now
        func read() throws -> BacklitControlSnapshot {
            try BacklitControlState.decode(Data(contentsOf: file), now: clock)
        }
        func publish() throws {
            // The isolated model has no physical readback. Supply the native
            // result separately so requested power cannot masquerade as output.
            let value = BacklitControlSnapshot(requestedEnabled: model.enabled, effectiveOutput: false,
                                               available: true, observedAt: clock)
            _ = try publication.publish(value, heartbeat: true) { sample in
                try JSONEncoder().encode(sample).write(to: file, options: .atomic)
            }
        }
        try publish()
        BacklitControlBridge.setPower = { value in
            _ = try read()
            try model.performControlCenterPower(value)
            try publish()
        }
        for power in [false, true] {
            let intent = SetBacklitControlPowerIntent()
            intent.value = power
            _ = try await intent.perform()
            XCTAssertEqual(model.enabled, power)
            XCTAssertEqual(try read().requestedEnabled, power)
            XCTAssertFalse(try read().effectiveOutput)
        }
        clock = now.addingTimeInterval(61)
        XCTAssertThrowsError(try BacklitControlBridge.perform(false))
        XCTAssertTrue(model.enabled)
        try publish()
        try BacklitControlBridge.perform(false)
        XCTAssertFalse(model.enabled)
        BacklitControlBridge.setPower = nil
        XCTAssertThrowsError(try BacklitControlBridge.perform(true))
        XCTAssertFalse(model.enabled)
        XCTAssertFalse(model.automationsEnabled)
    }

    func testRequestedAndEffectiveAreNotConflated() throws {
        for effective in [false, true] {
            let sample = BacklitControlSnapshot(requestedEnabled: true, effectiveOutput: effective, available: true, observedAt: now)
            let result = try BacklitControlState.decode(JSONEncoder().encode(sample), now: now)
            XCTAssertTrue(result.requestedEnabled)
            XCTAssertEqual(result.effectiveOutput, effective)
        }
    }
    func testMissingMalformedOversizedStaleFutureUnknownAndUnavailableAreNotOff() throws {
        for data in [Data(), Data("{}".utf8), Data(repeating: 0, count: 4097)] {
            XCTAssertThrowsError(try BacklitControlState.decode(data, now: now))
        }
        for sample in [
            BacklitControlSnapshot(schemaVersion: 2, requestedEnabled: false, effectiveOutput: false, available: true, observedAt: now),
            .init(requestedEnabled: false, effectiveOutput: false, available: false, observedAt: now),
            .init(requestedEnabled: false, effectiveOutput: true, available: true, observedAt: now),
            .init(requestedEnabled: false, effectiveOutput: false, available: true, observedAt: now.addingTimeInterval(-61)),
            .init(requestedEnabled: false, effectiveOutput: false, available: true, observedAt: now.addingTimeInterval(1))
        ] { XCTAssertThrowsError(try BacklitControlState.decode(JSONEncoder().encode(sample), now: now)) }
        let validOff = BacklitControlSnapshot(requestedEnabled: false, effectiveOutput: false, available: true, observedAt: now.addingTimeInterval(-60))
        XCTAssertFalse(try BacklitControlState.decode(JSONEncoder().encode(validOff), now: now).requestedEnabled)
    }
    func testFailedWakePublicationRetriesAndReloadsUnchangedStateOnce() throws {
        var publication = BacklitControlPublication()
        let sample = BacklitControlSnapshot(requestedEnabled: true, effectiveOutput: true, available: true, observedAt: now)
        XCTAssertTrue(publication.publish(sample) { _ in })
        XCTAssertThrowsError(try publication.publish(sample, forceReload: true) { _ in
            throw BacklitControlError.unavailable
        })
        XCTAssertTrue(publication.publish(sample) { _ in })
        XCTAssertFalse(publication.publish(sample) { _ in XCTFail("An unchanged sample should not be written twice.") })
    }

    func testUnchangedHeartbeatRefreshesSnapshotWithoutReloading() {
        var publication = BacklitControlPublication()
        var sample = BacklitControlSnapshot(requestedEnabled: false, effectiveOutput: false, available: true, observedAt: now)
        XCTAssertTrue(publication.publish(sample) { _ in })
        sample.observedAt = now.addingTimeInterval(20)
        var writtenAt: Date?
        XCTAssertFalse(publication.publish(sample, heartbeat: true) { writtenAt = $0.observedAt })
        XCTAssertEqual(writtenAt, sample.observedAt)
    }

    @MainActor func testExtensionWithoutHostHandlerCannotPerformPower() throws {
        BacklitControlBridge.setPower = nil
        XCTAssertThrowsError(try BacklitControlBridge.perform(true))
        XCTAssertThrowsError(try BacklitControlBridge.perform(false))
        var values: [Bool] = []
        BacklitControlBridge.setPower = { values.append($0) }
        defer { BacklitControlBridge.setPower = nil }
        try BacklitControlBridge.perform(false)
        XCTAssertEqual(values, [false])
    }
}
#endif
