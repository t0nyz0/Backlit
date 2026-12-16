import XCTest
@testable import Backlit
final class LogoMappingOwnershipTests: XCTestCase {
    let previous:[[Double]]=[[0,0],[1000,0]]
    let intended:[[Double]]=[[0,1000],[1000,1000]]
    func testStartupRetiresOnlyAStandaloneJournalWithVerifiedMatchingReadback() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originalJournal = directory.appendingPathComponent("logo-recovery.json")
        let original = try JSONEncoder().encode(previous)
        try original.write(to: originalJournal)

        for live in [nil, intended, [[0, -1], [1000, -1]]] as [[[Double]]?] {
            XCTAssertFalse(try LogoDevice.retireRestoredJournal(in: directory, sessionIsSafe: { true }, readMapping: { live }))
            XCTAssertEqual(try Data(contentsOf: originalJournal), original)
        }
        XCTAssertFalse(try LogoDevice.retireRestoredJournal(in: directory, sessionIsSafe: { false }, readMapping: { previous }))

        for name in ["fade-recovery.json", "lid-recovery.json", "automatic-recovery.json"] {
            let other = directory.appendingPathComponent(name)
            try Data().write(to: other)
            XCTAssertFalse(try LogoDevice.retireRestoredJournal(in: directory, sessionIsSafe: { true }, readMapping: { previous }))
            XCTAssertEqual(try Data(contentsOf: originalJournal), original)
            try FileManager.default.removeItem(at: other)
        }
        do {
            let owner = try FileLease(url: directory.appendingPathComponent("logo.lock"))
            try withExtendedLifetime(owner) {
                XCTAssertFalse(try LogoDevice.retireRestoredJournal(in: directory, sessionIsSafe: { true }, readMapping: { previous }))
                XCTAssertEqual(try Data(contentsOf: originalJournal), original)
            }
        }
        _ = try ClosedEffectSession.locked(directory: directory, wait: false) {
            XCTAssertFalse(try LogoDevice.retireRestoredJournal(in: directory, sessionIsSafe: { true }, readMapping: { previous }))
            XCTAssertEqual(try Data(contentsOf: originalJournal), original)
        }
        let unreadable = Data("malformed".utf8)
        try unreadable.write(to: originalJournal)
        XCTAssertFalse(try LogoDevice.retireRestoredJournal(in: directory, sessionIsSafe: { true }, readMapping: { previous }))
        XCTAssertEqual(try Data(contentsOf: originalJournal), unreadable)
        try original.write(to: originalJournal)
        XCTAssertTrue(try LogoDevice.retireRestoredJournal(in: directory, sessionIsSafe: { true }, readMapping: { previous }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalJournal.path))
    }

    func testMappingSuccessThenWakeFailureRemainsOwnedForRestore() {
        XCTAssertTrue(LogoDevice.matchesOwnedMapping(intended,confirmed:previous,pending:intended))
    }
    func testRejectedMappingRetainsPriorOwnershipForRestore() {
        XCTAssertTrue(LogoDevice.matchesOwnedMapping(previous,confirmed:previous,pending:intended))
    }
    func testCompetingMappingAndUnknownReadbackAreNotOwned() {
        XCTAssertFalse(LogoDevice.matchesOwnedMapping([[0,42],[1000,42]],confirmed:previous,pending:intended))
        XCTAssertFalse(LogoDevice.matchesOwnedMapping(nil,confirmed:previous,pending:intended))
    }
    func testPartialRestoreCanBeRetriedWithoutMistakingOriginalForCompetitor() {
        XCTAssertTrue(LogoDevice.matchesOwnedMapping(previous,confirmed:intended,pending:previous))
    }
}
