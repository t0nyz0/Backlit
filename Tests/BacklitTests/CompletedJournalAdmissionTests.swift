import XCTest
@testable import Backlit

/// Exercise the real receipt, journal and lock paths in a disposable directory.
/// No fixture creates a live device, starts a process or writes to the driver.
final class CompletedJournalAdmissionTests: XCTestCase {
    private final class Fixture {
        let directory: URL
        let token: UUID
        let owner: FileLease
        let original = [[0.0, 25.0], [1000.0, 700.0]]
        var journal: URL { directory.appendingPathComponent("logo-recovery.json") }
        var receipt: URL { directory.appendingPathComponent("fade-completed.json") }
        var sidecar: URL { directory.appendingPathComponent("fade-lease-\(token.uuidString)") }
        var context: FadeSafetyContext? = .init(lidClosed: false, sleeping: false, locked: false, generation: 1)
        var mapping: [[Double]]?
        var factor: Double? = 1
        var enabled: Bool? = true
        var keyboard: NSNumber? = 2
        var eligible = true
        var now = 0.0
        var waits = [Double]()
        var writes = 0
        var duringWait: ((Fixture) throws -> Void)?

        init(in directory: URL) throws {
            self.directory = directory
            owner = try FileLease(url: directory.appendingPathComponent("logo.lock"))
            let store = FadeRecoveryStore(directory: directory)
            let snapshot = FadeBatchSnapshot(context: .init(lidClosed: false, sleeping: false, locked: false, generation: 1),
                                             keyboardStates: [7: 2])
            token = try store.prepare(parentPID: 123, context: snapshot.context, keyboards: snapshot.keyboardStates)
            try store.acknowledgeWatchdog(token: token, watchdogPID: 456, parentAlive: { $0 == 123 })
            _ = try store.withPermission(token: token, watchdogAlive: { $0 == 456 }, snapshot: snapshot) {}
            try store.recover(token: token) { XCTAssertNotNil($0.pendingBatch) }
            mapping = original
            try JSONEncoder().encode(original).write(to: journal)
            try Data().write(to: sidecar)
        }

        func unexpectedWrite() -> Bool { writes += 1; return false }

        var hardware: LiveFadeHardware {
            .init(interface: .init(context: { self.context }, keyboardIDs: { [7] }, keyboardState: { _ in self.keyboard },
                duration: { _ in self.unexpectedWrite() }, logicalState: { _ in self.unexpectedWrite() },
                keyboardLogicalState: { _, _ in self.unexpectedWrite() }, keyboardClosed: { _ in self.unexpectedWrite() },
                factor: { self.factor }, logoEnabled: { self.enabled }, mapping: { self.mapping },
                setMapping: { _ in self.unexpectedWrite() }, refreshMapping: { self.unexpectedWrite() },
                now: { self.now }, wait: { delay in
                    self.waits.append(delay)
                    self.now += delay
                    do { try self.duringWait?(self) }
                    catch { XCTFail("Fixture change failed: \(error)") }
                }))
        }

        func finish() throws -> Bool {
            try LogoDevice.finishCompletedJournal(in: directory, token: token, original: original,
                                                   hardware: hardware, eligible: { self.eligible })
        }

        func assertRetained(file: StaticString = #filePath, line: UInt = #line) throws {
            let saved = try Data(contentsOf: journal)
            XCTAssertFalse(try finish(), file: file, line: line)
            XCTAssertEqual(try Data(contentsOf: journal), saved, file: file, line: line)
            XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path), file: file, line: line)
            XCTAssertEqual(writes, 0, file: file, line: line)
        }
    }

    private func fixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return try Fixture(in: dir)
    }

    func testOnlyMatchingReceiptWithStableEndpointRetiresOwnedFiles() throws {
        for level in [0.0, 1.0] {
            let f = try fixture()
            f.factor = level
            f.enabled = level > 0
            let receipt = try Data(contentsOf: f.receipt)
            let unrelated = f.directory.appendingPathComponent("fade-lease-\(UUID().uuidString)")
            try Data().write(to: unrelated)
            XCTAssertTrue(try f.finish())
            XCTAssertEqual(f.waits, [0.06])
            XCTAssertEqual(f.writes, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.journal.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.sidecar.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
            XCTAssertEqual(try Data(contentsOf: f.receipt), receipt)
        }
    }

    func testMissingCorruptOrDifferentReceiptCannotAuthorizeRetirement() throws {
        let f = try fixture(), other = try fixture()
        try FileManager.default.removeItem(at: f.receipt)
        try f.assertRetained()
        try Data("malformed".utf8).write(to: f.receipt)
        try f.assertRetained()
        try Data(contentsOf: other.receipt).write(to: f.receipt)
        try f.assertRetained()
        XCTAssertTrue(f.waits.isEmpty)
    }

    func testUnusedReceiptUnexpectedLeaseAndMismatchedPWMDoNotRetire() throws {
        let f = try fixture()
        let receipt = try Data(contentsOf: f.receipt)
        let unused = try JSONSerialization.data(withJSONObject: ["token": f.token.uuidString, "unusedSession": true])
        try unused.write(to: f.receipt)
        try f.assertRetained()
        try receipt.write(to: f.receipt)
        f.enabled = false
        try f.assertRetained()
        f.enabled = true
        try Data([1]).write(to: f.sidecar)
        try f.assertRetained()
    }

    private final class Interrupted: FadeEffectSession {
        let recoveryToken: UUID?
        var ownsIndependentSource = true
        var needsAnimation = false
        var issue: Error? = FadeTerminalObservationError.factorUnavailable
        init(_ token: UUID) { recoveryToken = token }
        func apply(_ brightness: Double, closedLidRequested: Bool, frameInterval: Double,
                   stableSourceLevel: Double?) throws -> FadeApplyResult { .applied }
        func restore() throws { if let issue { throw issue } }
    }

    func testOnlyInterruptedVerificationAllowsTheCoordinatorToRetireAnOwnedSession() throws {
        let f = try fixture()
        let session = Interrupted(f.token)
        let owner = FadeSessionCoordinator(physicalLid: { false }, makeSession: { _ in session })
        _ = try owner.apply(1, closedLidRequested: false, frameInterval: 0.1)
        XCTAssertFalse(owner.finishVerifiedRetirement(token: f.token) { XCTFail(); return true })
        session.issue = RuntimeServices.failure("Write rejected")
        XCTAssertThrowsError(try owner.restore())
        XCTAssertFalse(owner.finishVerifiedRetirement(token: f.token) { XCTFail(); return true })
        session.issue = FadeTerminalObservationError.contextChanged
        XCTAssertThrowsError(try owner.restore())
        XCTAssertFalse(owner.finishVerifiedRetirement(token: UUID()) { XCTFail(); return true })
        session.ownsIndependentSource = false
        XCTAssertFalse(owner.finishVerifiedRetirement(token: f.token) { XCTFail(); return true })
        session.ownsIndependentSource = true
        f.factor = nil
        XCTAssertFalse(try owner.finishVerifiedRetirement(token: f.token, verify: f.finish))
        XCTAssertTrue(owner.hasSession)
        f.factor = 1
        XCTAssertTrue(try owner.finishVerifiedRetirement(token: f.token, verify: f.finish))
        XCTAssertFalse(owner.hasSession)
        XCTAssertEqual(f.writes, 0)
        XCTAssertFalse(owner.finishVerifiedRetirement(token: f.token) { XCTFail(); return true })
    }

    func testReplacementTokensShareTheRetryLimitUntilRepairOrOneHealthyMinute() throws {
        for healthySeconds in [59, 60] {
            var now = 0.0
            var latest: Interrupted?
            let owner = FadeSessionCoordinator(physicalLid: { false }, now: { now }, makeSession: { _ in
                let session = Interrupted(UUID())
                latest = session
                return session
            })
            var tokens = Set<UUID>()
            for attempt in 1...4 {
                XCTAssertEqual(try owner.apply(1, closedLidRequested: false, frameInterval: 0.1), .applied)
                let token = try XCTUnwrap(owner.recoveryToken)
                XCTAssertTrue(tokens.insert(token).inserted)
                if attempt == 4 {
                    for _ in 0..<healthySeconds {
                        now += 1
                        XCTAssertEqual(try owner.apply(1, closedLidRequested: false, frameInterval: 0.1), .applied)
                    }
                }
                XCTAssertThrowsError(try owner.restore()) {
                    XCTAssertEqual($0 as? FadeTerminalObservationError, .factorUnavailable)
                }
                let allowed = attempt <= 3 || healthySeconds == 60
                var checks = 0
                XCTAssertEqual(owner.finishVerifiedRetirement(token: token) { checks += 1; return true }, allowed)
                XCTAssertEqual(checks, allowed ? 1 : 0)
                if !allowed {
                    XCTAssertEqual(owner.recoveryToken, token)
                    latest?.issue = nil
                    try owner.restore()
                }
                XCTAssertFalse(owner.hasSession)
            }
        }
    }

    func testActiveRecoveryJournalsAndBusyLockPreventAdmission() throws {
        for name in ["fade-recovery.json", "lid-recovery.json", "automatic-recovery.json"] {
            let f = try fixture()
            let blocker = f.directory.appendingPathComponent(name)
            try Data().write(to: blocker)
            try f.assertRetained()
            XCTAssertTrue(f.waits.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: blocker.path))
        }
        let f = try fixture()
        let locked = try ClosedEffectSession.locked(directory: f.directory, wait: false) {
            try f.assertRetained()
            return true
        }
        XCTAssertEqual(locked, true)
        XCTAssertTrue(f.waits.isEmpty)
    }

    func testSavedAndObservedCurvesMustMatchTheOwnedOriginal() throws {
        let f = try fixture()
        f.mapping = nil
        try f.assertRetained()
        f.mapping = [[0, 25], [1000, 900]]
        try f.assertRetained()
        f.mapping = f.original
        try JSONEncoder().encode([[0, 25], [1000, 900]]).write(to: f.journal)
        try f.assertRetained()
        try Data("malformed".utf8).write(to: f.journal)
        try f.assertRetained()
        XCTAssertTrue(f.waits.isEmpty)
    }

    func testUnknownAndNonterminalFactorsDoNotCountAsAvailable() throws {
        let f = try fixture()
        for level: Double? in [nil, .nan, .infinity, -0.1, 1.1, 0.5] {
            f.factor = level
            try f.assertRetained()
        }
        XCTAssertTrue(f.waits.isEmpty)
    }

    func testBothObservationsMustStillDescribeTheSameOpenSession() throws {
        let changes: [(Fixture) -> Void] = [
            { $0.factor = 0 }, { $0.factor = nil }, { $0.factor = .nan },
            { $0.enabled = false }, { $0.enabled = nil },
            { $0.keyboard = 1 }, { $0.keyboard = nil }, { $0.mapping = nil },
            { $0.mapping = [[0, 30], [1000, 700]] }, { $0.context = nil },
            { $0.context = .init(lidClosed: false, sleeping: false, locked: false, generation: 3) },
            { $0.context = .init(lidClosed: false, sleeping: false, locked: true, generation: 2) },
            { $0.context = .init(lidClosed: true, sleeping: false, locked: false, generation: 2) },
            { $0.context = .init(lidClosed: false, sleeping: true, locked: false, generation: 2) },
            { $0.eligible = false }
        ]
        for change in changes {
            let f = try fixture()
            f.duringWait = change
            try f.assertRetained()
            XCTAssertEqual(f.waits, [0.06])
        }
    }

    func testUnsafeInitialStateNeverStartsAStabilityWait() throws {
        let f = try fixture()
        f.eligible = false
        try f.assertRetained()
        f.eligible = true
        for state: FadeSafetyContext? in [
            nil, .init(lidClosed: false, sleeping: false, locked: true, generation: 1),
            .init(lidClosed: true, sleeping: false, locked: false, generation: 1),
            .init(lidClosed: false, sleeping: true, locked: false, generation: 1)
        ] {
            f.context = state
            try f.assertRetained()
        }
        XCTAssertTrue(f.waits.isEmpty)
    }

    func testReceiptAndOtherJournalsAreRecheckedAfterWaiting() throws {
        let other = try fixture()
        let f = try fixture()
        f.duringWait = { try Data(contentsOf: other.receipt).write(to: $0.receipt) }
        try f.assertRetained()
        XCTAssertEqual(f.waits, [0.06])
        let g = try fixture()
        g.duringWait = { try Data().write(to: $0.directory.appendingPathComponent("lid-recovery.json")) }
        try g.assertRetained()
        XCTAssertEqual(g.waits, [0.06])
    }

    func testStableOpenEndpointRejectsStaleEarlyAndNonfiniteReads() throws {
        for end in [0, 0.01, 0.6, Double.nan] {
            let f = try fixture()
            f.duringWait = { $0.now = end }
            XCTAssertFalse(f.hardware.stableOpenEndpoint(original: f.original, eligible: { true }))
            XCTAssertEqual(f.writes, 0)
            XCTAssertEqual(try Data(contentsOf: f.journal), try JSONEncoder().encode(f.original))
        }
    }
}
