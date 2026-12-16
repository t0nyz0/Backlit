import Darwin
import Foundation

enum ActivityMetric: String, CaseIterable, Identifiable {
    case cpu, memory, network
    var id: String { rawValue }
    var title: String { self == .cpu ? "CPU" : rawValue.capitalized }
}

struct ActivityReading: Equatable {
    let utilization: Double
    let downloadMbps: Double
    let uploadMbps: Double

    init(utilization: Double, downloadMbps: Double = 0, uploadMbps: Double = 0) {
        self.utilization = utilization.isFinite ? min(1, max(0, utilization)) : 0
        self.downloadMbps = downloadMbps
        self.uploadMbps = uploadMbps
    }
}

/// Retains a single baseline for the selected rate. The caller controls sampling cadence.
struct SystemActivitySampler {
    struct Traffic: Equatable {
        let received: UInt64
        let sent: UInt64
        let name: String
        let lastChange: Int64
    }

    typealias NetworkSample = (time: TimeInterval, interfaces: [UInt16: Traffic])

    enum Counters {
        case cpu(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)
        case network([UInt16: Traffic])
    }

    private let networkSample: () -> NetworkSample?
    private var previous: (time: TimeInterval, counters: Counters)?

    init(networkSample: @escaping () -> NetworkSample? = SystemActivitySampler.readNetwork) {
        self.networkSample = networkSample
    }

    mutating func reset() { previous = nil }

    mutating func sample(_ metric: ActivityMetric, now: TimeInterval, networkScaleMbps: Double) -> ActivityReading? {
        switch metric {
        case .memory:
            reset()
            return Self.readMemory()
        case .cpu:
            return update(Self.readCPU(), now: now, networkScaleMbps: networkScaleMbps)
        case .network:
            // The frame can start well before the counters are read. Use the
            // snapshot's own uptime for the rate, keeping frame time for scheduling.
            guard now.isFinite, let sample = networkSample() else {
                reset()
                return nil
            }
            return update(.network(sample.interfaces), now: sample.time, networkScaleMbps: networkScaleMbps)
        }
    }

    mutating func update(_ current: Counters?, now: TimeInterval, networkScaleMbps: Double) -> ActivityReading? {
        guard let current, now.isFinite else {
            reset()
            return nil
        }
        let baseline = previous
        previous = (now, current)
        guard let baseline else { return nil }
        let elapsed = now - baseline.time
        guard elapsed > 0, elapsed <= 5 else { return nil }

        switch (current, baseline.counters) {
        case let (.cpu(user, system, idle, nice), .cpu(oldUser, oldSystem, oldIdle, oldNice)):
            // Each Mach tick counter wraps independently. An implausible jump indicates a reset.
            let busy = UInt64(user &- oldUser) + UInt64(system &- oldSystem) + UInt64(nice &- oldNice)
            let total = busy + UInt64(idle &- oldIdle)
            guard total > 0, total < UInt32.max / 2 else { return nil }
            return ActivityReading(utilization: Double(busy) / Double(total))

        case let (.network(interfaces), .network(oldInterfaces)):
            guard networkScaleMbps.isFinite, networkScaleMbps > 0 else { return nil }
            var received = 0.0, sent = 0.0
            for (index, bytes) in interfaces {
                // Indexes can be reused. A different adapter or a link reset
                // starts a fresh baseline for just that interface.
                guard let old = oldInterfaces[index], bytes.name == old.name, bytes.lastChange == old.lastChange,
                      bytes.received >= old.received, bytes.sent >= old.sent else { continue }
                received += Double(bytes.received - old.received)
                sent += Double(bytes.sent - old.sent)
            }
            let download = received * 8 / elapsed / 1_000_000
            let upload = sent * 8 / elapsed / 1_000_000
            let utilization = (download + upload) / networkScaleMbps
            guard utilization.isFinite else { return nil }
            return ActivityReading(utilization: utilization, downloadMbps: download, uploadMbps: upload)

        default: return nil
        }
    }

    private static func readCPU() -> Counters? {
        var info = host_cpu_load_info_data_t()
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let ok = withUnsafeMutableBytes(of: &info) { bytes in
            let words = bytes.bindMemory(to: integer_t.self)
            var count = mach_msg_type_number_t(words.count)
            return host_statistics(host, HOST_CPU_LOAD_INFO, words.baseAddress, &count) == KERN_SUCCESS
                && count == words.count
        }
        guard ok else { return nil }
        let (user, system, idle, nice) = info.cpu_ticks
        return .cpu(user: user, system: system, idle: idle, nice: nice)
    }

    private static func readMemory() -> ActivityReading? {
        var info = vm_statistics64_data_t()
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        // Older macOS kernels may return fewer words than the build SDK defines.
        guard let offset = MemoryLayout<vm_statistics64_data_t>.offset(of: \.internal_page_count) else { return nil }
        let required = offset + MemoryLayout<natural_t>.size
        let ok = withUnsafeMutableBytes(of: &info) { bytes in
            let words = bytes.bindMemory(to: integer_t.self)
            var count = mach_msg_type_number_t(words.count)
            return host_statistics64(host, HOST_VM_INFO64, words.baseAddress, &count) == KERN_SUCCESS
                && Int(count) * MemoryLayout<integer_t>.size >= required
        }
        guard ok else { return nil }
        let pages = ProcessInfo.processInfo.physicalMemory / UInt64(getpagesize())
        return memory(anonymous: info.internal_page_count, purgeable: info.purgeable_count,
                      wired: info.wire_count, compressed: info.compressor_page_count, physicalPages: pages)
    }

    /// Estimate resident use, excluding file-backed cache and counting compressed pages at physical size.
    static func memory(anonymous: UInt32, purgeable: UInt32, wired: UInt32, compressed: UInt32,
                       physicalPages: UInt64) -> ActivityReading? {
        guard physicalPages > 0 else { return nil }
        let used = UInt64(anonymous - min(anonymous, purgeable)) + UInt64(wired) + UInt64(compressed)
        return ActivityReading(utilization: Double(used) / Double(physicalPages))
    }

    // Link-layer records provide 64-bit byte counters even on fast links.
    static func readNetwork() -> NetworkSample? {
        var mib = [CTL_NET, PF_ROUTE, 0, AF_LINK, NET_RT_IFLIST2, 0]
        let count = u_int(mib.count)
        var size = 0
        guard sysctl(&mib, count, nil, &size, nil, 0) == 0, (1...4_194_304).contains(size) else { return nil }
        var buffer = Data(count: size)
        return buffer.withUnsafeMutableBytes { bytes in
            guard sysctl(&mib, count, bytes.baseAddress, &size, nil, 0) == 0, size <= bytes.count else { return nil }
            let time = ProcessInfo.processInfo.systemUptime
            guard let interfaces = traffic(in: UnsafeRawBufferPointer(rebasing: bytes[..<size])) else { return nil }
            return (time, interfaces)
        }
    }

    static func traffic(in bytes: UnsafeRawBufferPointer) -> [UInt16: Traffic]? {
        guard let nameOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) else { return nil }
        let headerSize = MemoryLayout<if_msghdr2>.size
        var counters = [UInt16: Traffic]()
        var offset = 0
        while offset < bytes.count {
            // Routing messages share a four-byte prefix. Skip other message types by length.
            guard bytes.count - offset >= 4 else { return nil }
            let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard length >= 4, length <= bytes.count - offset else { return nil }
            defer { offset += length }
            guard bytes[offset + 2] == RTM_VERSION, bytes[offset + 3] == RTM_IFINFO2 else { continue }
            guard length >= headerSize else { return nil }
            let header = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
            let active = IFF_UP | IFF_RUNNING
            guard header.ifm_flags & active == active, header.ifm_data.ifi_type == IFT_ETHER else { continue }

            // Count the underlying enN adapters only, avoiding loopback, bridges and VPN duplicates.
            guard header.ifm_addrs & RTA_IFP != 0 else { continue }
            guard length - headerSize >= MemoryLayout<sockaddr_dl>.size else { return nil }
            let link = bytes.loadUnaligned(fromByteOffset: offset + headerSize, as: sockaddr_dl.self)
            let nameLength = Int(link.sdl_nlen)
            guard link.sdl_family == AF_LINK, nameOffset + nameLength <= link.sdl_len,
                  link.sdl_len <= length - headerSize else { return nil }
            let start = offset + headerSize + nameOffset
            let name = bytes[start..<(start + nameLength)]
            guard name.count > 2, name.starts(with: "en".utf8),
                  name.dropFirst(2).allSatisfy({ (48...57).contains($0) }) else { continue }
            let change = header.ifm_data.ifi_lastchange
            counters[header.ifm_index] = Traffic(
                received: header.ifm_data.ifi_ibytes, sent: header.ifm_data.ifi_obytes,
                name: String(decoding: name, as: UTF8.self),
                lastChange: Int64(change.tv_sec) * 1_000_000 + Int64(change.tv_usec)
            )
        }
        return counters
    }
}
