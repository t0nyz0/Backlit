import Darwin
import XCTest
@testable import Backlit

private extension SystemActivitySampler.Traffic {
    init(received: UInt64, sent: UInt64, name: String = "en0") {
        self.init(received: received, sent: sent, name: name, lastChange: 0)
    }
}

final class SystemActivityTests: XCTestCase {
    private typealias Sampler = SystemActivitySampler
    private typealias Traffic = Sampler.Traffic
    private let idle = Sampler.Counters.cpu(user: 0, system: 0, idle: 100, nice: 0)

    func testCPUMeasuresAllBusyStatesAndBothEndpoints() {
        var sampler = Sampler()
        XCTAssertNil(sampler.update(idle, now: 1, networkScaleMbps: 100))
        let states: [Sampler.Counters] = [
            .cpu(user: 0, system: 0, idle: 200, nice: 0),
            .cpu(user: 10, system: 10, idle: 275, nice: 5),
            .cpu(user: 110, system: 10, idle: 275, nice: 5)
        ]
        let levels = states.enumerated().map { i, state in
            sampler.update(state, now: Double(i + 2), networkScaleMbps: 100)?.utilization
        }
        XCTAssertEqual(levels, [0, 0.25, 1])
    }

    func testCPUWrapIsValidButResetOrFrozenTickCountIsUnavailable() {
        var sampler = Sampler()
        let before = Sampler.Counters.cpu(user: .max - 2, system: 40, idle: .max - 1, nice: 0)
        let after = Sampler.Counters.cpu(user: 2, system: 40, idle: 3, nice: 0)
        XCTAssertNil(sampler.update(before, now: 1, networkScaleMbps: 1))
        XCTAssertEqual(sampler.update(after, now: 2, networkScaleMbps: 1)?.utilization, 0.5)
        XCTAssertNil(sampler.update(after, now: 3, networkScaleMbps: 1))
        XCTAssertNil(sampler.update(idle, now: 4, networkScaleMbps: 1))
    }

    func testMemoryCountsResidentPagesWithoutPurgeableCacheAndHandlesBadTotals() {
        XCTAssertEqual(Sampler.memory(anonymous: 40, purgeable: 10, wired: 15, compressed: 5, physicalPages: 100)?.utilization, 0.5)
        XCTAssertEqual(Sampler.memory(anonymous: 4, purgeable: 7, wired: 0, compressed: 0, physicalPages: 100)?.utilization, 0)
        XCTAssertEqual(Sampler.memory(anonymous: .max, purgeable: 0, wired: .max, compressed: .max, physicalPages: 100)?.utilization, 1)
        XCTAssertNil(Sampler.memory(anonymous: 10, purgeable: 0, wired: 0, compressed: 0, physicalPages: 0))
    }

    func testNetworkUsesActualElapsedTimeAndCombinesBothDirectionsAcrossAdapters() {
        var sampler = Sampler()
        let start = Traffic(received: 10_000_000_000, sent: 50_000_000_000)
        XCTAssertNil(sampler.update(.network([2: start, 5: start]), now: 0, networkScaleMbps: 100))
        let traffic: [UInt16: Traffic] = [
            2: Traffic(received: start.received + 10_000_000, sent: start.sent),
            5: Traffic(received: start.received, sent: start.sent + 2_500_000)
        ]
        XCTAssertEqual(sampler.update(.network(traffic), now: 2, networkScaleMbps: 100),
                       ActivityReading(utilization: 0.5, downloadMbps: 40, uploadMbps: 10))
        XCTAssertEqual(sampler.update(.network(traffic), now: 3, networkScaleMbps: 100), ActivityReading(utilization: 0))
        let burst = Traffic(received: start.received + 20_000_000, sent: start.sent)
        XCTAssertEqual(sampler.update(.network([2: burst]), now: 3.5, networkScaleMbps: 50),
                       ActivityReading(utilization: 1, downloadMbps: 160))
    }

    func testNetworkIgnoresNewReplacedAndResetCountersWithoutLosingStableAdapters() {
        let original = Traffic(received: 2_000_000, sent: 2_000_000)
        var sampler = Sampler()
        XCTAssertNil(sampler.update(.network([1: original, 2: original]), now: 0, networkScaleMbps: 10))
        let changed: [UInt16: Traffic] = [
            1: Traffic(received: 0, sent: .max),
            2: Traffic(received: 2_125_000, sent: original.sent),
            3: Traffic(received: .max, sent: .max)
        ]
        XCTAssertEqual(sampler.update(.network(changed), now: 1, networkScaleMbps: 10),
                       ActivityReading(utilization: 0.1, downloadMbps: 1))
        XCTAssertEqual(sampler.update(.network([:]), now: 2, networkScaleMbps: 10)?.utilization, 0)
        XCTAssertEqual(sampler.update(.network(changed), now: 3, networkScaleMbps: 10)?.utilization, 0)
    }

    func testInvalidNetworkSettingsAndClockCannotCreateSpikes() {
        for scale in [0, -1, .infinity, Double.nan] {
            var sampler = Sampler()
            XCTAssertNil(sampler.update(.network([:]), now: 1, networkScaleMbps: 100))
            XCTAssertNil(sampler.update(.network([:]), now: 2, networkScaleMbps: scale))
        }
        for time in [0, 1, 7, .infinity, Double.nan] {
            var sampler = Sampler()
            XCTAssertNil(sampler.update(idle, now: 1, networkScaleMbps: 100))
            XCTAssertNil(sampler.update(.cpu(user: 100, system: 0, idle: 100, nice: 0), now: time, networkScaleMbps: 100))
        }
    }

    func testNewBaselineAfterSourceChangeFailureOrExplicitReset() {
        var sampler = Sampler()
        let busy = Sampler.Counters.cpu(user: 100, system: 0, idle: 100, nice: 0)
        XCTAssertNil(sampler.update(.network([:]), now: 0, networkScaleMbps: 1))
        XCTAssertNil(sampler.update(idle, now: 1, networkScaleMbps: 1))
        XCTAssertNil(sampler.update(nil, now: 2, networkScaleMbps: 1))
        XCTAssertNil(sampler.update(busy, now: 3, networkScaleMbps: 1))
        XCTAssertNil(sampler.update(.network([:]), now: 4, networkScaleMbps: 1))
        sampler.reset()
        XCTAssertNil(sampler.update(.network([:]), now: 5, networkScaleMbps: 1))
    }

    private func record(_ name: String, index: UInt16, flags: Int32 = IFF_UP | IFF_RUNNING,
                        received: UInt64 = 10_000_000_000, changedAt: Int32 = 0) -> Data {
        var header = if_msghdr2()
        var link = sockaddr_dl()
        header.ifm_msglen = UInt16(MemoryLayout.size(ofValue: header) + MemoryLayout.size(ofValue: link))
        header.ifm_version = UInt8(RTM_VERSION)
        header.ifm_type = UInt8(RTM_IFINFO2)
        header.ifm_flags = flags
        header.ifm_addrs = RTA_IFP
        header.ifm_index = index
        header.ifm_data.ifi_type = UInt8(IFT_ETHER)
        header.ifm_data.ifi_lastchange.tv_usec = changedAt
        header.ifm_data.ifi_ibytes = received
        header.ifm_data.ifi_obytes = 50_000_000_000
        link.sdl_len = UInt8(MemoryLayout.size(ofValue: link))
        link.sdl_family = UInt8(AF_LINK)
        link.sdl_nlen = UInt8(name.utf8.count)
        withUnsafeMutableBytes(of: &link.sdl_data) { $0.copyBytes(from: name.utf8) }
        return withUnsafeBytes(of: header) { Data($0) } + withUnsafeBytes(of: link) { Data($0) }
    }

    func testLinkParserExcludesInactiveLoopbackTunnelAndVirtualInterfaces() {
        var records = Data([5, 0, UInt8(RTM_VERSION), 0, 0]) // Unknown message, next header is unaligned.
        for (index, name) in ["lo0", "utun4", "awdl0", "bridge0", "en", "enX", "en0", "en12"].enumerated() {
            records += record(name, index: UInt16(index + 1))
        }
        records += record("en5", index: 9, flags: IFF_UP)
        records += record("en6", index: 10, flags: IFF_RUNNING)
        let first = Traffic(received: 10_000_000_000, sent: 50_000_000_000, name: "en0")
        let second = Traffic(received: 10_000_000_000, sent: 50_000_000_000, name: "en12")
        XCTAssertEqual(records.withUnsafeBytes(Sampler.traffic), [7: first, 8: second])
    }

    func testLinkParserRejectsTruncatedRecordsAndOutOfBoundsNames() throws {
        let valid = record("en0", index: 1)
        for size in 1..<valid.count {
            XCTAssertNil(valid.prefix(size).withUnsafeBytes(Sampler.traffic))
        }
        XCTAssertNil(Data([0, 0, 0, 0]).withUnsafeBytes(Sampler.traffic))
        let nameLength = try XCTUnwrap(MemoryLayout<sockaddr_dl>.offset(of: \.sdl_nlen))
        var bad = valid
        bad[MemoryLayout<if_msghdr2>.size + nameLength] = 255
        XCTAssertNil(bad.withUnsafeBytes(Sampler.traffic))
    }

    func testReviewRegressionNetworkInterfaceReplacement() throws {
        let old = try XCTUnwrap(record("en0", index: 3).withUnsafeBytes(Sampler.traffic))
        let fresh = try XCTUnwrap(record("en7", index: 3, received: 11_000_000_000).withUnsafeBytes(Sampler.traffic))
        var sampler = Sampler()
        _ = sampler.update(.network(old), now: 0, networkScaleMbps: 100)
        let first = sampler.update(.network(fresh), now: 1, networkScaleMbps: 100)
        XCTAssertEqual(first, ActivityReading(utilization: 0), "New adapter counters are a baseline, not a transfer")
    }

    func testReplacingOrReconnectingOneLinkPreservesTheOtherAndResumesNextInterval() throws {
        for name in ["en0", "en7"] {
            var sampler = Sampler()
            let first = record("en0", index: 3) + record("en1", index: 4)
            let changed: Int32 = name == "en0" ? 1 : 0
            let second = record(name, index: 3, received: 11_000_000_000, changedAt: changed)
                + record("en1", index: 4, received: 10_000_125_000)
            let third = record(name, index: 3, received: 11_000_125_000, changedAt: changed)
                + record("en1", index: 4, received: 10_000_250_000)
            func reading(_ data: Data, at time: TimeInterval) throws -> ActivityReading? {
                let counters = try XCTUnwrap(data.withUnsafeBytes(Sampler.traffic))
                return sampler.update(.network(counters), now: time, networkScaleMbps: 10)
            }
            XCTAssertNil(try reading(first, at: 1))
            XCTAssertEqual(try reading(second, at: 2), ActivityReading(utilization: 0.1, downloadMbps: 1))
            XCTAssertEqual(try reading(third, at: 3), ActivityReading(utilization: 0.2, downloadMbps: 2))
        }
    }

    func testNetworkUsesCounterReadTimeWhenFramesStallBeforeSampling() {
        // 8 Mbps throughout, but the middle frame was delayed by 250 ms.
        var time = 0.0
        var sampler = Sampler(networkSample: {
            (time, [3: Traffic(received: UInt64(time * 1_000_000), sent: 0)])
        })
        XCTAssertNil(sampler.sample(.network, now: 0, networkScaleMbps: 100))
        time = 1.25
        XCTAssertEqual(sampler.sample(.network, now: 1, networkScaleMbps: 100),
                       ActivityReading(utilization: 0.08, downloadMbps: 8))
        time = 2
        XCTAssertEqual(sampler.sample(.network, now: 2, networkScaleMbps: 100),
                       ActivityReading(utilization: 0.08, downloadMbps: 8))
    }
}
